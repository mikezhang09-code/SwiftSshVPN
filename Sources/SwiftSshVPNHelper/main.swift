import Foundation
import Darwin
import CryptoKit
import HelperAuthorization

private let helperInstallDir = "/Library/PrivilegedHelperTools/com.swiftsshvpn.helper"
private let hevInstalledPath = "\(helperInstallDir)/hev-socks5-tunnel"
private let vpnHelperShPath = "\(helperInstallDir)/vpn-helper.sh"
private let socketPath = "/var/run/com.swiftsshvpn.helper.sock"
private let runRootDir = "/var/run/swiftsshvpn"
private let authorizedClientPath = "\(helperInstallDir)/\(HelperAuthorization.recordFileName)"
private let helperProtocolVersion = "3"

private struct HelperRequest: Decodable {
    let cmd: String
    let socksPort: Int?
    let vpsIP: String?
    let ipv6TcpEnabled: Bool?
    let bypassCidrs: [String]?
    let proxyCidrs: [String]?
    let dnsServers: [String]?
    let offset: UInt64?
}

private struct HelperResponse: Encodable {
    var ok: Bool
    var error: String? = nil
    var version: String? = nil
    var hevSha256: String? = nil
    var helperShSha256: String? = nil
    var runDir: String? = nil
    var status: String? = nil
    var logDelta: String? = nil
    var nextOffset: UInt64? = nil
    var authorized: Bool? = nil
}

private final class HelperDaemonState {
    private let lock = NSLock()
    private var activeRunDir: String?
    private var activeProcess: Process?

    func currentRunDir() -> String? {
        lock.withLock { activeRunDir }
    }

    func setActive(runDir: String, process: Process) {
        lock.withLock {
            activeRunDir = runDir
            activeProcess = process
        }
    }

    func stopActive() {
        let (dir, proc) = lock.withLock { () -> (String?, Process?) in
            let d = activeRunDir
            let p = activeProcess
            activeRunDir = nil
            activeProcess = nil
            return (d, p)
        }
        guard let dir else { return }
        let stopFile = "\(dir)/stop"
        FileManager.default.createFile(atPath: stopFile, contents: Data())

        let statusFile = "\(dir)/status"
        let deadline = Date().addingTimeInterval(3.5)
        while Date() < deadline {
            if let text = try? String(contentsOfFile: statusFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               text == "stopped" {
                break
            }
            if let proc, !proc.isRunning {
                break
            }
            usleep(100_000)
        }
        if let proc, proc.isRunning {
            proc.terminate()
            usleep(200_000)
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        try? FileManager.default.removeItem(atPath: dir)
    }
}

private func sha256Hex(ofFile path: String) -> String {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return "" }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func isValidIPv4(_ value: String) -> Bool {
    var v4 = in_addr()
    return inet_pton(AF_INET, value, &v4) == 1
}

private func isValidIP(_ value: String) -> Bool {
    if isValidIPv4(value) { return true }
    var v6 = in6_addr()
    return inet_pton(AF_INET6, value, &v6) == 1
}

private func normalizeCIDR(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          trimmed.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "." || $0 == ":" || $0 == "/") }) else {
        return nil
    }
    let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 1 || parts.count == 2 else { return nil }
    let ipPart = String(parts[0])

    var v4 = in_addr()
    if inet_pton(AF_INET, ipPart, &v4) == 1 {
        let prefix: Int
        if parts.count == 2 {
            guard let p = Int(parts[1]), (0...32).contains(p) else { return nil }
            prefix = p
        } else {
            prefix = 32
        }
        let hostMask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << UInt32(32 - prefix))
        let net = UInt32(bigEndian: v4.s_addr) & hostMask
        var netAddr = in_addr(s_addr: net.bigEndian)
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &netAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return "\(String(cString: buf))/\(prefix)"
    }

    var v6 = in6_addr()
    if inet_pton(AF_INET6, ipPart, &v6) == 1 {
        let prefix: Int
        if parts.count == 2 {
            guard let p = Int(parts[1]), (0...128).contains(p) else { return nil }
            prefix = p
        } else {
            prefix = 128
        }
        return "\(ipPart)/\(prefix)"
    }
    return nil
}

private struct PeerCredentials {
    let uid: uid_t
    let pid: pid_t
    let auditToken: Data
}

private func peerCredentials(fd: Int32) -> PeerCredentials? {
    var uid: uid_t = 65534
    var gid: gid_t = 65534
    guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
    guard uid != 65534 else { return nil }

    var peerPid: pid_t = 0
    var pidLen = socklen_t(MemoryLayout<pid_t>.size)
    // SOL_LOCAL (0), LOCAL_PEERPID (2)
    guard getsockopt(fd, 0, 2, &peerPid, &pidLen) == 0, peerPid > 0 else { return nil }

    // SOL_LOCAL (0), LOCAL_PEERTOKEN (6): audit token pins the exact peer process (no PID reuse race).
    var token = audit_token_t()
    var tokenLen = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getsockopt(fd, 0, 6, &token, &tokenLen) == 0 else { return nil }
    let tokenData = withUnsafeBytes(of: &token) { Data($0) }
    return PeerCredentials(uid: uid, pid: peerPid, auditToken: tokenData)
}

/// Loads the install-time client record, ignoring it unless it is root-owned and not
/// writable by group or other.
private func loadAuthorizedClientRecord() -> AuthorizedClientRecord? {
    var st = stat()
    guard lstat(authorizedClientPath, &st) == 0,
          (st.st_mode & S_IFMT) == S_IFREG,
          st.st_uid == 0,
          (st.st_mode & (S_IWGRP | S_IWOTH)) == 0,
          let data = FileManager.default.contents(atPath: authorizedClientPath) else {
        return nil
    }
    return HelperAuthorization.decode(data)
}

private func authorize(_ creds: PeerCredentials) -> ClientAuthorizationDecision {
    let record = loadAuthorizedClientRecord()
    let needsCode = !(record?.cdhash.isEmpty ?? true)
    let peerCdhash = needsCode ? HelperAuthorization.cdhash(forAuditToken: creds.auditToken) : nil
    return HelperAuthorization.decide(peerUid: creds.uid, peerCdhash: peerCdhash, record: record)
}

private func ensureRootRunDirectory() throws -> String {
    let fm = FileManager.default
    if !fm.fileExists(atPath: runRootDir) {
        try fm.createDirectory(atPath: runRootDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    } else {
        try fm.setAttributes([.posixPermissions: 0o755, .ownerAccountID: 0, .groupOwnerAccountID: 0], ofItemAtPath: runRootDir)
    }

    let sessionDir = "\(runRootDir)/session-\(UUID().uuidString.prefix(8))"
    try fm.createDirectory(atPath: sessionDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755, .ownerAccountID: 0, .groupOwnerAccountID: 0])
    return sessionDir
}

private func handleClient(fd: Int32, state: HelperDaemonState) {
    defer { Darwin.close(fd) }

    guard let creds = peerCredentials(fd: fd) else {
        let err = HelperResponse(ok: false, error: "Unauthorized socket peer")
        if let data = try? JSONEncoder().encode(err) {
            var line = data
            line.append(0x0a)
            _ = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, line.count) }
        }
        return
    }

    var reqData = Data()
    var buf = [UInt8](repeating: 0, count: 8192)
    let readDeadline = Date().addingTimeInterval(2.0)
    while Date() < readDeadline && reqData.count < 2_097_152 {
        let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if n > 0 {
            reqData.append(contentsOf: buf[..<n])
            if reqData.contains(0x0a) { break }
        } else if n == 0 {
            break
        } else if errno == EINTR {
            continue
        } else {
            break
        }
    }

    if let nl = reqData.firstIndex(of: 0x0a) {
        reqData = reqData[..<nl]
    }

    let resp = dispatch(requestData: reqData, peer: creds, state: state)
    if let encoded = try? JSONEncoder().encode(resp) {
        var out = encoded
        out.append(0x0a)
        var sent = 0
        out.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while sent < out.count {
                let w = Darwin.write(fd, base.advanced(by: sent), out.count - sent)
                if w > 0 {
                    sent += w
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }
}

private func dispatch(requestData: Data, peer: PeerCredentials, state: HelperDaemonState) -> HelperResponse {
    guard let req = try? JSONDecoder().decode(HelperRequest.self, from: requestData) else {
        return HelperResponse(ok: false, error: "Invalid helper request payload")
    }

    let decision = authorize(peer)

    // `info` is read-only and lets an unauthorized app discover it must reinstall the helper.
    if req.cmd == "info" {
        return HelperResponse(
            ok: true,
            version: helperProtocolVersion,
            hevSha256: sha256Hex(ofFile: hevInstalledPath),
            helperShSha256: sha256Hex(ofFile: vpnHelperShPath),
            authorized: decision.isAuthorized
        )
    }

    if case .denied(let reason) = decision {
        fputs("[helper] rejected '\(req.cmd)' from uid=\(peer.uid) pid=\(peer.pid): \(reason)\n", stderr)
        return HelperResponse(ok: false, error: "Unauthorized: \(reason)")
    }

    let peerPid = peer.pid
    switch req.cmd {

    case "start":
        guard let socksPort = req.socksPort, (1024...65535).contains(socksPort) else {
            return HelperResponse(ok: false, error: "Invalid SOCKS5 port")
        }
        guard let vpsIP = req.vpsIP?.trimmingCharacters(in: .whitespacesAndNewlines), isValidIP(vpsIP) else {
            return HelperResponse(ok: false, error: "Invalid VPS IP address")
        }
        guard FileManager.default.isExecutableFile(atPath: hevInstalledPath),
              FileManager.default.isExecutableFile(atPath: vpnHelperShPath) else {
            return HelperResponse(ok: false, error: "Installed helper binaries missing under \(helperInstallDir)")
        }

        state.stopActive()

        let validatedBypass = (req.bypassCidrs ?? []).compactMap(normalizeCIDR)
        let validatedProxy = (req.proxyCidrs ?? []).compactMap(normalizeCIDR)
        let validatedDns = (req.dnsServers ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { isValidIPv4($0) }
        let dnsArg = (validatedDns.isEmpty ? ["1.1.1.1", "8.8.8.8"] : validatedDns).joined(separator: " ")

        do {
            let runDir = try ensureRootRunDirectory()
            let bypassFile = "\(runDir)/bypass_cidrs.txt"
            let proxyFile = "\(runDir)/proxy_cidrs.txt"
            try validatedBypass.joined(separator: "\n").appending(validatedBypass.isEmpty ? "" : "\n")
                .write(toFile: bypassFile, atomically: true, encoding: .utf8)
            try validatedProxy.joined(separator: "\n").appending(validatedProxy.isEmpty ? "" : "\n")
                .write(toFile: proxyFile, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: bypassFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: proxyFile)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [
                vpnHelperShPath,
                hevInstalledPath,
                "\(socksPort)",
                vpsIP,
                runDir,
                "\(peerPid)",
                (req.ipv6TcpEnabled ?? true) ? "1" : "0",
                validatedBypass.isEmpty ? "" : bypassFile,
                validatedProxy.isEmpty ? "" : proxyFile,
                dnsArg
            ]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice

            try proc.run()
            state.setActive(runDir: runDir, process: proc)
            return HelperResponse(ok: true, runDir: runDir)
        } catch {
            return HelperResponse(ok: false, error: error.localizedDescription)
        }

    case "poll":
        guard let dir = state.currentRunDir() else {
            return HelperResponse(ok: true, status: "stopped", logDelta: "", nextOffset: req.offset ?? 0)
        }
        let status = (try? String(contentsOfFile: "\(dir)/status", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "starting"
        var delta = ""
        var nextOffset = req.offset ?? 0
        if let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: "\(dir)/helper.log")) {
            let fileSize = (try? handle.seekToEnd()) ?? 0
            if fileSize < nextOffset { nextOffset = 0 }
            if fileSize > nextOffset {
                try? handle.seek(toOffset: nextOffset)
                if let data = try? handle.readToEnd(), !data.isEmpty {
                    nextOffset += UInt64(data.count)
                    delta = String(data: data, encoding: .utf8) ?? ""
                }
            }
            try? handle.close()
        }
        return HelperResponse(ok: true, runDir: dir, status: status, logDelta: delta, nextOffset: nextOffset)

    case "stop":
        state.stopActive()
        return HelperResponse(ok: true, status: "stopped")

    default:
        return HelperResponse(ok: false, error: "Unsupported helper command")
    }
}

private func runDaemon() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let state = HelperDaemonState()

    signal(SIGTERM, SIG_IGN)
    let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
    sigTermSrc.setEventHandler {
        state.stopActive()
        unlink(socketPath)
        exit(0)
    }
    sigTermSrc.resume()

    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
        perror("socket")
        exit(1)
    }
    unlink(socketPath)

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    _ = socketPath.withCString { cstr in
        withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
            strncpy(dst, cstr, maxLen - 1)
        }
    }

    let bindRes = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard bindRes == 0 else {
        perror("bind")
        exit(1)
    }
    chown(socketPath, 0, 20) // root:staff
    chmod(socketPath, 0o660)

    guard Darwin.listen(fd, 16) == 0 else {
        perror("listen")
        exit(1)
    }

    while true {
        let clientFd = Darwin.accept(fd, nil, nil)
        if clientFd < 0 {
            if errno == EINTR { continue }
            usleep(10_000)
            continue
        }
        DispatchQueue.global(qos: .userInitiated).async {
            handleClient(fd: clientFd, state: state)
        }
    }
}

if CommandLine.arguments.contains("--daemon") {
    runDaemon()
} else {
    fputs("Usage: SwiftSshVPNHelper --daemon\n", stderr)
    exit(1)
}
