import Foundation
import Darwin

/// Manages an OpenSSH `/usr/bin/ssh -N -D` child process for high-concurrency,
/// pipelined `direct-tcpip` multiplexing after `CSSH` completes host-key & auth checks.
final class OpenSshTunnelProcess: @unchecked Sendable, TunnelWorkerHandle {
    let workerId = UUID()
    let socksPort: UInt16
    private(set) var controlSocketPath: String?

    private var process: Process?
    private var askpassDir: URL?
    private var stderrPipe: Pipe?
    private var stopping = false
    private var _lastErrorLine: String?
    private let lock = NSLock()

    var isRunning: Bool {
        lock.withLock { process?.isRunning ?? false }
    }

    var lastErrorLine: String? {
        lock.withLock { _lastErrorLine }
    }

    var onLog: ((String) -> Void)?
    var onUnexpectedExit: ((Int32) -> Void)?

    init() throws {
        self.socksPort = try OpenSshTunnelProcess.pickFreeLoopbackPort()
    }

    deinit {
        stop()
    }

    /// Options that make ssh connect to `address` without looking up `hostname`, and still check
    /// the host key recorded for `hostname`. ssh adds no port to an alias, so it is spelled the
    /// way known_hosts spells a host on another port.
    static func dialAddressOptions(address: String, hostname: String, port: Int) -> [String] {
        let host = hostname.lowercased()
        return ["-o", "HostName=\(address)", "-o", "HostKeyAlias=\(port == 22 ? host : "[\(host)]:\(port)")"]
    }

    func start(
        hostname: String,
        port: Int,
        username: String,
        keyPath: String?,
        secret: String?,
        knownHostsFiles: [String],
        hostKeyChecking: HostKeyChecking = .strict,
        forceIPv4: Bool = false,
        enableControlMaster: Bool = false,
        allowPubkeyAgent: Bool = false,
        jumpArguments: [String] = [],
        askpassDenyHosts: [String] = [],
        identityAgent: String = "",
        keepalive: SshKeepaliveSettings = .default,
        dialAddress: String? = nil
    ) async throws {
        var env = ProcessInfo.processInfo.environment
        var args: [String] = [
            "-N", "-T",
            "-D", "127.0.0.1:\(socksPort)",
            "-p", "\(port)",
            "-o", "ExitOnForwardFailure=yes"
        ]
        args += keepalive.sshOptions
        args += [
            "-o", "TCPKeepAlive=yes",
            "-o", "Compression=no",
            "-o", "IPQoS=throughput",
            "-o", "Ciphers=^aes128-gcm@openssh.com,aes256-gcm@openssh.com,chacha20-poly1305@openssh.com",
            "-o", "ConnectTimeout=8",
            "-o", "StrictHostKeyChecking=\(hostKeyChecking.rawValue)"
        ]
        // With a jump host, a pinned address belongs to the jump host's command, not to the VPS.
        if let dialAddress, jumpArguments.isEmpty {
            args += Self.dialAddressOptions(address: dialAddress, hostname: hostname, port: port)
        }
        args += jumpArguments
        let cleanAgent = SshConfigParser.expandPath(identityAgent.trimmingCharacters(in: .whitespacesAndNewlines))
        if !cleanAgent.isEmpty {
            args += ["-o", "IdentityAgent=\(cleanAgent)"]
            if cleanAgent != "none" && env["SSH_AUTH_SOCK"] == nil {
                env["SSH_AUTH_SOCK"] = cleanAgent
            }
        } else if allowPubkeyAgent, env["SSH_AUTH_SOCK"] == nil, let detected = SshKeyDiscovery.detectedAgentSocket() {
            args += ["-o", "IdentityAgent=\(detected)"]
            env["SSH_AUTH_SOCK"] = detected
        }
        if enableControlMaster {
            let sockPath = "/tmp/sshvpn-cm-\(ProcessInfo.processInfo.processIdentifier)-\(socksPort)"
            try? FileManager.default.removeItem(atPath: sockPath)
            self.controlSocketPath = sockPath
            args += [
                "-o", "ControlMaster=yes",
                "-o", "ControlPath=\(sockPath)",
                "-o", "ControlPersist=no"
            ]
        } else {
            args += ["-o", "ControlMaster=no"]
        }
        if forceIPv4 {
            args.insert("-4", at: 0)
        }

        let existingHosts = knownHostsFiles.filter { !$0.isEmpty }
        if !existingHosts.isEmpty {
            let quoted = existingHosts
                .map { "\"\($0)\"" }
                .joined(separator: " ")
            args += ["-o", "UserKnownHostsFile=\(quoted)"]
        }

        if let keyPath, !keyPath.isEmpty {
            let isFidoKey = SshKeyDiscovery.isSecurityKeyFile(path: keyPath)
            args += [
                "-i", keyPath,
                "-o", "IdentitiesOnly=yes",
                "-o", "PubkeyAuthentication=yes",
                "-o", "PasswordAuthentication=no",
                "-o", "KbdInteractiveAuthentication=no"
            ]
            if !isFidoKey && (secret ?? "").isEmpty && !allowPubkeyAgent && cleanAgent.isEmpty {
                args += ["-o", "BatchMode=yes"]
            }
        } else if allowPubkeyAgent || !cleanAgent.isEmpty {
            args += [
                "-o", "PubkeyAuthentication=yes",
                "-o", "PasswordAuthentication=no",
                "-o", "KbdInteractiveAuthentication=no",
                "-o", "BatchMode=yes"
            ]
        } else {
            args += [
                "-o", "PubkeyAuthentication=no",
                "-o", "PasswordAuthentication=yes"
            ]
        }

        if let secret, !secret.isEmpty {
            self.askpassDir = try Self.createAskpassEnv(secret: secret, env: &env, denyHosts: askpassDenyHosts)
        }

        args.append("\(username)@\(hostname)")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = args
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice

        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice
        self.stderrPipe = errPipe

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") {
                let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    let sanitized = ConnectionEvent.redactSensitiveTokens(clean)
                    self?.lock.withLock { self?._lastErrorLine = sanitized }
                    self?.onLog?("[ssh] \(sanitized)")
                }
            }
        }

        proc.terminationHandler = { [weak self] p in
            guard let self else { return }
            // The readability handler clears itself at EOF. Clearing it here instead can drop
            // ssh's last stderr line, the one that says why it exited, when termination is
            // reported before that line has been read.
            let intentional = self.lock.withLock { self.stopping }
            if !intentional {
                self.onUnexpectedExit?(p.terminationStatus)
            }
        }

        self.process = proc
        try proc.run()
        onLog?("[ssh] starting OpenSSH -D 127.0.0.1:\(socksPort) -> \(username)@\(hostname):\(port)")

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = Date().addingTimeInterval(12)
                while Date() < deadline {
                    if !proc.isRunning {
                        self.cleanupAskpass()
                        // stderr is read on another queue; give its final line a moment to land
                        // so callers can tell a local network fault from a server problem.
                        var reason = self.lastErrorLine
                        for _ in 0..<50 where reason == nil {
                            usleep(10_000)
                            reason = self.lastErrorLine
                        }
                        let detail = reason.map { ": \($0)" } ?? ""
                        cont.resume(throwing: NSError(
                            domain: "OpenSshTunnelProcess",
                            code: Int(proc.terminationStatus),
                            userInfo: [NSLocalizedDescriptionKey: "OpenSSH exited with status \(proc.terminationStatus)\(detail)"]
                        ))
                        return
                    }
                    if OpenSshTunnelProcess.isLoopbackPortReady(self.socksPort) {
                        self.cleanupAskpass()
                        self.onLog?("[ssh] OpenSSH -D ready on 127.0.0.1:\(self.socksPort)")
                        cont.resume()
                        return
                    }
                    usleep(20_000)
                }

                self.stop()
                cont.resume(throwing: NSError(
                    domain: "OpenSshTunnelProcess",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for OpenSSH SOCKS5 listener"]
                ))
            }
        }
    }

    func stop() {
        let proc: Process? = lock.withLock {
            if stopping { return nil }
            stopping = true
            let p = process
            process = nil
            return p
        }
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe = nil
        if let proc, proc.isRunning {
            proc.terminate()
        }
        cleanupControlSocket()
        cleanupAskpass()
    }

    private func cleanupControlSocket() {
        if let sockPath = controlSocketPath {
            controlSocketPath = nil
            try? FileManager.default.removeItem(atPath: sockPath)
        }
    }

    /// Writes a password helper that answers ssh's password, passphrase and PIN prompts with
    /// `secret`. It refuses every other prompt, and any prompt that names one of `denyHosts`: a
    /// jump host started by `-J` inherits the helper, and must not be sent the VPS's password.
    static func createAskpassEnv(secret: String, env: inout [String: String], denyHosts: [String] = []) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftsshvpn-ap-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let secretURL = dir.appendingPathComponent("secret")
        try Data((secret + "\n").utf8).write(to: secretURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secretURL.path)

        let denyURL = dir.appendingPathComponent("deny")
        let deny = denyHosts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        try Data((deny.joined(separator: "\n") + "\n").utf8).write(to: denyURL, options: .atomic)

        let scriptURL = dir.appendingPathComponent("askpass.sh")
        let script = askpassScript(denyFile: denyURL.path)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        env["DISPLAY"] = "1"
        env["SSH_ASKPASS"] = scriptURL.path
        env["SSH_ASKPASS_REQUIRE"] = "force"
        env["SWIFTSSHVPN_ASKPASS_FILE"] = secretURL.path
        env.removeValue(forKey: "SWIFTSSHVPN_ASKPASS_SECRET")
        return dir
    }

    /// The helper script. `$1` is ssh's prompt, such as `user@host's password: `,
    /// `(user@host) Password:` or `Enter passphrase for key '/path': `.
    static func askpassScript(denyFile: String) -> String {
        let quotedDeny = "'" + denyFile.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return """
        #!/bin/sh
        prompt=$(printf '%s' "$1" | /usr/bin/tr '[:upper:]' '[:lower:]')
        case "$prompt" in
          *password*|*passphrase*|*pin*) ;;
          *) exit 1 ;;
        esac
        while IFS= read -r host; do
          [ -n "$host" ] || continue
          case "$prompt" in
            *"@$host'"*|*"@$host)"*|*"@$host:"*|*"@[$host]"*) exit 1 ;;
          esac
        done < \(quotedDeny)
        exec /bin/cat "$SWIFTSSHVPN_ASKPASS_FILE"

        """
    }

    private func cleanupAskpass() {
        if let dir = askpassDir {
            askpassDir = nil
            try? FileManager.default.removeItem(at: dir)
        }
    }

    static func pickFreeLoopbackPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "OpenSshTunnelProcess", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate ephemeral port"])
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            throw NSError(domain: "OpenSshTunnelProcess", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to bind ephemeral port"])
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else {
            throw NSError(domain: "OpenSshTunnelProcess", code: 3, userInfo: [NSLocalizedDescriptionKey: "getsockname failed"])
        }
        return UInt16(bigEndian: bound.sin_port)
    }

    private static func isLoopbackPortReady(_ port: UInt16) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        _ = Darwin.fcntl(fd, F_SETFL, Darwin.fcntl(fd, F_GETFL) | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian

        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected != 0 {
            if errno != EINPROGRESS { return false }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard Darwin.poll(&pfd, 1, 50) > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
                return false
            }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0, soError == 0 else {
                return false
            }
        }

        var greeting: [UInt8] = [0x05, 0x01, 0x00]
        let sent = greeting.withUnsafeMutableBytes { raw in
            Darwin.send(fd, raw.baseAddress, raw.count, 0)
        }
        guard sent == greeting.count else { return false }

        var pfdIn = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard Darwin.poll(&pfdIn, 1, 50) > 0, (pfdIn.revents & Int16(POLLIN)) != 0 else {
            return false
        }

        var reply = [UInt8](repeating: 0, count: 2)
        let received = reply.withUnsafeMutableBytes { raw in
            Darwin.recv(fd, raw.baseAddress, raw.count, 0)
        }
        return received == 2 && reply[0] == 0x05 && reply[1] == 0x00
    }
}
