import Foundation
import Darwin
import CryptoKit
import HelperAuthorization

private let helperInstallDir = "/Library/PrivilegedHelperTools/com.swiftsshvpn.helper"
private let hevInstalledPath = "\(helperInstallDir)/hev-socks5-tunnel"
private let vpnHelperShPath = "\(helperInstallDir)/vpn-helper.sh"
private let socketPath = "/var/run/com.swiftsshvpn.helper.sock"
private let runRootDir = "/var/run/swiftsshvpn"
private let pfTokenFilePath = "\(runRootDir)/pf_killswitch.token"
/// Root-only record of the active run and PF ownership, read by the next daemon at startup.
private let journalFilePath = "\(runRootDir)/helper_journal.json"
private let authorizedClientPath = "\(helperInstallDir)/\(HelperAuthorization.recordFileName)"
/// Serializes all mutating lifecycle & PF operations (`start`, `stop`, `killswitch`) so
/// overlapping requests cannot interleave teardown, PF rules, and successor startup.
private let lifecycleQueue = DispatchQueue(label: "com.swiftsshvpn.helper.lifecycle")

private final class HelperDaemonState {
    private struct PfConfig {
        let vpsIP: String
        let sshPort: Int
        let bypassCidrs: [String]
    }

    private let lock = NSLock()
    private var activeRunId: String?
    private var activeRunDir: String?
    /// The run's process when this daemon started it. Nil for a run adopted at startup.
    private var activeProcess: Process?
    private var activePid: pid_t?
    private var activeAppPid: pid_t?
    private var activeUtunInterface: String?
    private var pfEnableToken: String?
    private var pfKillSwitchActive = false
    /// The run that owns the anchor and PF token. See `HelperRunOwnership`.
    private var pfOwnerRunId: String?
    /// The app that started `pfOwnerRunId`. It outlives the run's own `activeAppPid`, so a
    /// daemon restart during a repair still knows protection is in use.
    private var pfOwnerAppPid: pid_t?
    private var pfConfig: PfConfig?

    func currentSession(requestedRunId: String?) -> (runId: String, runDir: String)? {
        lock.withLock {
            guard HelperRunOwnership.pollMatches(requestedRunId: requestedRunId, activeRunId: activeRunId),
                  let runId = activeRunId,
                  let dir = activeRunDir else {
                return nil
            }
            return (runId, dir)
        }
    }

    func setActive(runId: String, runDir: String, process: Process, appPid: pid_t) {
        lock.withLock {
            activeRunId = runId
            activeRunDir = runDir
            activeProcess = process
            activePid = process.processIdentifier
            activeAppPid = appPid
            activeUtunInterface = nil
        }
        persistJournal()
    }

    /// Makes `runId` the owner of PF protection. A starting run takes over whatever protection
    /// a preserving predecessor left in place.
    func takePfOwnership(runId: String, appPid: pid_t) {
        lock.withLock {
            pfOwnerRunId = runId
            pfOwnerAppPid = appPid
        }
        persistJournal()
    }

    /// Whether a daemon being stopped by launchd keeps PF protection for its successor.
    func keepKillSwitchOnShutdown() -> Bool {
        let (active, owner, appPid) = lock.withLock { (pfKillSwitchActive, pfOwnerRunId, pfOwnerAppPid) }
        return HelperRunOwnership.keepKillSwitchOnShutdown(
            pfActive: active,
            pfOwnerRunId: owner,
            ownerAppAlive: appPid.map(Self.isProcessAlive) ?? false
        )
    }

    func killSwitchChangeAllowed(block: Bool, requestedRunId: String?) -> Bool {
        lock.withLock {
            HelperRunOwnership.killSwitchChangeAllowed(
                block: block,
                requestedRunId: requestedRunId,
                activeRunId: activeRunId,
                pfOwnerRunId: pfOwnerRunId
            )
        }
    }

    func currentUtunInterface() -> String? {
        lock.withLock { activeUtunInterface }
    }

    func needsUtunKillSwitchSync(runId: String, utunInterface: String) -> Bool {
        lock.withLock {
            activeRunId == runId && pfKillSwitchActive && activeUtunInterface != utunInterface
        }
    }

    /// Re-renders the PF kill-switch anchor once `vpn-helper.sh` reports the concrete `utunN`
    /// interface (macOS PF treats literal `utun` as an interface name, not a wildcard/group).
    func bindUtunInterfaceIfNeeded(runId: String, utunInterface: String) {
        let work: (PfConfig, Bool)? = lock.withLock {
            guard activeRunId == runId else { return nil }
            let changed = (activeUtunInterface != utunInterface)
            activeUtunInterface = utunInterface
            guard changed, pfKillSwitchActive, let config = pfConfig else { return nil }
            return (config, true)
        }
        guard let (config, _) = work else { return }
        if let err = enableSystemKillSwitch(
            vpsIP: config.vpsIP,
            sshPort: config.sshPort,
            utunInterface: utunInterface,
            bypassCidrs: config.bypassCidrs
        ) {
            fputs("[helper] Warning: failed updating PF anchor for \(utunInterface): \(err)\n", stderr)
        }
    }

    func enableSystemKillSwitch(vpsIP: String, sshPort: Int, utunInterface: String?, bypassCidrs: [String]) -> String? {
        defer { persistJournal() }
        guard let rules = PfKillSwitchPolicy.renderAnchorRules(
            vpsIP: vpsIP,
            sshPort: sshPort,
            utunInterface: utunInterface,
            bypassCidrs: bypassCidrs
        ) else {
            return "Invalid parameters for PF kill switch rules"
        }

        let loadResult = runPfctl(arguments: ["-a", PfKillSwitchPolicy.anchorName, "-f", "-"], stdinText: rules)
        guard loadResult.exitCode == 0 else {
            return "pfctl failed loading anchor: \(loadResult.stderr)"
        }

        let config = PfConfig(vpsIP: vpsIP, sshPort: sshPort, bypassCidrs: bypassCidrs)
        let needsToken = lock.withLock { () -> Bool in
            pfConfig = config
            return pfEnableToken == nil
        }
        if needsToken {
            let enableRes = runPfctl(arguments: ["-E"], stdinText: nil)
            // `pfctl -E` prints "Token : <number>" to stderr.
            let combined = "\(enableRes.stdout)\n\(enableRes.stderr)"
            let outcome = PfKillSwitchPolicy.evaluateEnable(
                exitCode: enableRes.exitCode,
                output: combined,
                statusInfo: {
                    let info = self.runPfctl(arguments: ["-s", "info"], stdinText: nil)
                    return info.exitCode == 0 ? info.stdout : nil
                }
            )
            switch outcome {
            case .enabled(let token):
                if let token {
                    lock.withLock {
                        pfEnableToken = token
                        pfKillSwitchActive = true
                    }
                    try? token.write(toFile: pfTokenFilePath, atomically: true, encoding: .utf8)
                } else {
                    fputs("[helper] Warning: pfctl -E printed no token; PF confirmed Enabled via pfctl -s info\n", stderr)
                    lock.withLock { pfKillSwitchActive = true }
                }
            case .failed(let reason, let strayToken):
                if let strayToken {
                    _ = runPfctl(arguments: ["-X", strayToken], stdinText: nil)
                }
                lock.withLock { pfKillSwitchActive = false }
                return reason
            }
        } else {
            lock.withLock { pfKillSwitchActive = true }
        }
        return nil
    }

    /// Flushes the app's anchor and releases its PF token. Idempotent: a second call only
    /// flushes an already-empty anchor.
    func disableSystemKillSwitch() {
        let token = lock.withLock { () -> String? in
            let t = pfEnableToken
            pfEnableToken = nil
            pfKillSwitchActive = false
            pfOwnerRunId = nil
            pfOwnerAppPid = nil
            pfConfig = nil
            return t
        }
        _ = runPfctl(arguments: ["-a", PfKillSwitchPolicy.anchorName, "-F", "all"], stdinText: nil)
        let effectiveToken = token ?? Self.readTokenFile()
        if let effectiveToken, !effectiveToken.isEmpty {
            _ = runPfctl(arguments: ["-X", effectiveToken], stdinText: nil)
        }
        try? FileManager.default.removeItem(atPath: pfTokenFilePath)
        persistJournal()
    }

    // MARK: - Journal and startup recovery

    private static func readTokenFile() -> String? {
        guard let text = try? String(contentsOfFile: pfTokenFilePath, encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    private func journalSnapshot() -> HelperRunJournal {
        lock.withLock {
            HelperRunJournal(
                runId: activeRunId,
                runDir: activeRunDir,
                pid: activePid,
                appPid: activeAppPid ?? pfOwnerAppPid,
                pfOwnerRunId: pfOwnerRunId,
                pfActive: pfKillSwitchActive,
                vpsIP: pfConfig?.vpsIP,
                sshPort: pfConfig?.sshPort
            )
        }
    }

    /// Writes what this daemon owns to a root-only file, or removes it when nothing is owned.
    private func persistJournal() {
        let journal = journalSnapshot()
        if journal.isEmpty {
            try? FileManager.default.removeItem(atPath: journalFilePath)
            return
        }
        guard let data = try? JSONEncoder().encode(journal) else { return }
        let url = URL(fileURLWithPath: journalFilePath)
        do {
            if !FileManager.default.fileExists(atPath: runRootDir) {
                try FileManager.default.createDirectory(
                    atPath: runRootDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o755]
                )
            }
            try data.write(to: url, options: .atomic)
            chmod(journalFilePath, 0o600)
        } catch {
            fputs("[helper] Warning: could not write run journal: \(error.localizedDescription)\n", stderr)
        }
    }

    private static func loadJournal() -> HelperStartupRecovery.JournalState {
        guard FileManager.default.fileExists(atPath: journalFilePath) else { return .missing }
        guard let data = FileManager.default.contents(atPath: journalFilePath),
              let journal = try? JSONDecoder().decode(HelperRunJournal.self, from: data) else {
            return .malformed
        }
        return .valid(journal)
    }

    private static func isProcessAlive(_ pid: pid_t) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    /// True when `pid` is still the `vpn-helper.sh` process for `runDir`, not a reused PID.
    private static func runProcessIsAlive(pid: pid_t, runDir: String) -> Bool {
        guard isProcessAlive(pid), FileManager.default.fileExists(atPath: runDir) else { return false }
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-o", "command=", "-p", "\(pid)"]
        let out = Pipe()
        ps.standardOutput = out
        ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return false }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        let command = String(data: data, encoding: .utf8) ?? ""
        return command.contains(vpnHelperShPath) && command.contains(runDir)
    }

    private static func readBypassCidrs(runDir: String?) -> [String] {
        guard let runDir,
              let text = try? String(contentsOfFile: "\(runDir)/bypass_cidrs.txt", encoding: .utf8) else {
            return []
        }
        return text.split(whereSeparator: \.isNewline).map(String.init)
    }

    /// Replaces the old unconditional anchor flush: decides from the journal whether the
    /// previous daemon's run and protection are still in use before touching PF.
    func recoverAtStartup() {
        let journalState = Self.loadJournal()
        var record: HelperRunJournal?
        if case .valid(let j) = journalState { record = j }

        let runAlive: Bool = {
            guard let j = record, j.runId != nil, let pid = j.pid, let dir = j.runDir else { return false }
            return Self.runProcessIsAlive(pid: pid, runDir: dir)
        }()
        let appAlive = record?.appPid.map(Self.isProcessAlive) ?? false
        let anchorRules = runPfctl(arguments: ["-a", PfKillSwitchPolicy.anchorName, "-s", "rules"], stdinText: nil)
        let anchorHasRules = anchorRules.exitCode == 0
            && !anchorRules.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let action = HelperStartupRecovery.decide(
            journal: journalState,
            runAlive: runAlive,
            appAlive: appAlive,
            anchorHasRules: anchorHasRules
        )
        let token = Self.readTokenFile()

        switch action {
        case .adopt:
            guard let j = record, let runId = j.runId, let dir = j.runDir, let pid = j.pid else { return }
            let status = (try? String(contentsOfFile: "\(dir)/status", encoding: .utf8)) ?? ""
            lock.withLock {
                activeRunId = runId
                activeRunDir = dir
                activeProcess = nil
                activePid = pid
                activeAppPid = j.appPid
                activeUtunInterface = PfKillSwitchPolicy.utunInterface(fromStatus: status)
                pfOwnerRunId = j.pfOwnerRunId
                pfOwnerAppPid = j.pfOwnerRunId == nil ? nil : j.appPid
                pfKillSwitchActive = j.pfActive && anchorHasRules
                pfEnableToken = token
                if let ip = j.vpsIP {
                    pfConfig = PfConfig(vpsIP: ip, sshPort: j.sshPort ?? 22, bypassCidrs: Self.readBypassCidrs(runDir: dir))
                }
            }
            fputs("[helper] Adopted live run \(runId) (pid \(pid)) from the previous daemon\n", stderr)
            persistJournal()

        case .keepProtection:
            guard let j = record else { return }
            lock.withLock {
                pfOwnerRunId = j.pfOwnerRunId ?? j.runId
                pfOwnerAppPid = j.appPid
                pfKillSwitchActive = anchorHasRules
                pfEnableToken = token
                if let ip = j.vpsIP {
                    pfConfig = PfConfig(vpsIP: ip, sshPort: j.sshPort ?? 22, bypassCidrs: Self.readBypassCidrs(runDir: j.runDir))
                }
            }
            if let dir = j.runDir { try? FileManager.default.removeItem(atPath: dir) }
            fputs("[helper] Previous run is gone but its app is alive; keeping kill-switch protection for hand-over\n", stderr)
            persistJournal()

        case .failClosed:
            lock.withLock {
                pfOwnerRunId = nil
                pfOwnerAppPid = nil
                pfKillSwitchActive = true
                pfEnableToken = token
            }
            fputs("[helper] Run journal unreadable while the kill-switch anchor has rules; keeping protection until the next start\n", stderr)
            persistJournal()

        case .cleanup:
            if let dir = record?.runDir { try? FileManager.default.removeItem(atPath: dir) }
            disableSystemKillSwitch()
        }
    }

    // MARK: - Stop

    /// Stops the active run.
    ///
    /// - Parameters:
    ///   - expectedRunId: the run a client asks to stop. Ignored when `force` is true.
    ///   - force: helper-internal unscoped stop (daemon shutdown, a new `start` superseding the
    ///     old run). Never reachable from a client request.
    ///   - preserveKillSwitch: keep PF protection in place for a successor to take over.
    @discardableResult
    func stopActive(expectedRunId: String?, force: Bool = false, preserveKillSwitch: Bool = false) -> HelperStopOutcome {
        struct Decision {
            var proceed = false
            var superseded = false
            var disablePf = false
            var dir: String?
            var proc: Process?
            var pid: pid_t?
        }
        let decision = lock.withLock { () -> Decision in
            var d = Decision()
            let current = activeRunId
            d.proceed = force
                ? current != nil
                : HelperRunOwnership.stopShouldProceed(requestedRunId: expectedRunId, activeRunId: current)
            d.superseded = !force && !d.proceed && current != nil
            d.disablePf = force
                ? !preserveKillSwitch
                : HelperRunOwnership.shouldDisableKillSwitchOnStop(
                    requestedRunId: expectedRunId,
                    activeRunId: current,
                    pfOwnerRunId: pfOwnerRunId,
                    preserveKillSwitch: preserveKillSwitch
                )
            if d.proceed {
                d.dir = activeRunDir
                d.proc = activeProcess
                d.pid = activePid
                activeRunId = nil
                activeRunDir = nil
                activeProcess = nil
                activePid = nil
                activeAppPid = nil
                activeUtunInterface = nil
            }
            return d
        }

        guard decision.proceed, let dir = decision.dir else {
            if decision.disablePf {
                disableSystemKillSwitch()
            } else {
                persistJournal()
            }
            return decision.superseded ? .superseded : .alreadyStopped
        }

        let proc = decision.proc
        let pid = decision.pid
        func isRunning() -> Bool {
            if let proc { return proc.isRunning }
            if let pid { return Self.isProcessAlive(pid) }
            return false
        }

        let stopFile = "\(dir)/stop"
        FileManager.default.createFile(atPath: stopFile, contents: Data())

        let statusFile = "\(dir)/status"
        let deadline = Date().addingTimeInterval(3.5)
        var cleanExit = false
        while Date() < deadline {
            if let text = try? String(contentsOfFile: statusFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               text == "stopped" {
                cleanExit = true
                break
            }
            if !isRunning() {
                cleanExit = true
                break
            }
            usleep(100_000)
        }
        if isRunning() {
            if let proc {
                proc.terminate()
            } else if let pid {
                kill(pid, SIGTERM)
            }
            usleep(200_000)
            if isRunning(), let pid {
                kill(pid, SIGKILL)
            }
        }
        try? FileManager.default.removeItem(atPath: dir)
        if decision.disablePf {
            disableSystemKillSwitch()
        } else {
            persistJournal()
        }
        return cleanExit ? .stopped : .stopTimedOut("vpn-helper.sh did not report stopped within 3.5s")
    }

    private func runPfctl(arguments: [String], stdinText: String?, timeoutSeconds: TimeInterval = 10.0) -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Write large rule sets (e.g. China bypass CIDRs) via a temp file instead of calling
        // `Pipe.fileHandleForWriting.write(...)` synchronously before `proc.run()`, which deadlocks
        // once stdin exceeds the kernel pipe buffer (~16-64 KB).
        var tempStdinURL: URL?
        var tempStdinHandle: FileHandle?
        if let stdinText {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("swiftsshvpn-pfctl-\(UUID().uuidString).conf")
            do {
                try Data(stdinText.utf8).write(to: url, options: .atomic)
                chmod(url.path, 0o600)
                let handle = try FileHandle(forReadingFrom: url)
                proc.standardInput = handle
                tempStdinURL = url
                tempStdinHandle = handle
            } catch {
                try? FileManager.default.removeItem(at: url)
                return (-1, "", error.localizedDescription)
            }
        } else {
            proc.standardInput = FileHandle.nullDevice
        }

        defer {
            try? tempStdinHandle?.close()
            if let tempStdinURL {
                try? FileManager.default.removeItem(at: tempStdinURL)
            }
        }

        do {
            let exited = DispatchSemaphore(value: 0)
            proc.terminationHandler = { _ in
                exited.signal()
            }
            try proc.run()

            // Drain stdout and stderr concurrently so large `pfctl` output can never fill a pipe
            // buffer and stall before termination.
            let drainGroup = DispatchGroup()
            var outData = Data()
            var errData = Data()

            drainGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                drainGroup.leave()
            }

            drainGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                drainGroup.leave()
            }

            if exited.wait(timeout: .now() + timeoutSeconds) == .timedOut {
                proc.terminate()
                _ = exited.wait(timeout: .now() + 1.0)
                _ = drainGroup.wait(timeout: .now() + 1.0)
                return (-1, String(data: outData, encoding: .utf8) ?? "", "pfctl timed out after \(Int(timeoutSeconds))s")
            }

            proc.waitUntilExit()
            _ = drainGroup.wait(timeout: .now() + 2.0)
            let out = String(data: outData, encoding: .utf8) ?? ""
            let err = String(data: errData, encoding: .utf8) ?? ""
            return (proc.terminationStatus, out, err)
        } catch {
            return (-1, "", error.localizedDescription)
        }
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

    // Must precede any read: without kernel I/O timeouts a peer that connects and stays silent
    // blocks in `read` forever and holds this handler's thread.
    HelperSocket.applyIoTimeouts(fd: fd)

    guard let creds = peerCredentials(fd: fd) else {
        let err = HelperControlResponse(ok: false, error: "Unauthorized socket peer")
        if let data = try? JSONEncoder().encode(err) {
            HelperSocket.writeResponseLine(fd: fd, payload: data)
        }
        return
    }

    guard let reqData = HelperSocket.readRequestLine(
        fd: fd,
        deadline: Date().addingTimeInterval(HelperSocket.requestDeadlineSeconds)
    ) else {
        fputs("[helper] dropped stalled or oversized request from uid=\(creds.uid) pid=\(creds.pid)\n", stderr)
        return
    }

    let resp = dispatch(requestData: reqData, peer: creds, state: state)
    if let encoded = try? JSONEncoder().encode(resp) {
        HelperSocket.writeResponseLine(fd: fd, payload: encoded)
    }
}

private func dispatch(requestData: Data, peer: PeerCredentials, state: HelperDaemonState) -> HelperControlResponse {
    guard let req = try? JSONDecoder().decode(HelperControlRequest.self, from: requestData) else {
        return HelperControlResponse(ok: false, error: "Invalid helper request payload")
    }

    let decision = authorize(peer)

    // `info` is read-only and lets an unauthorized or version-mismatched app discover it must reinstall the helper.
    if req.cmd == "info" {
        return HelperControlResponse(
            ok: true,
            version: HelperProtocol.version,
            hevSha256: sha256Hex(ofFile: hevInstalledPath),
            helperShSha256: sha256Hex(ofFile: vpnHelperShPath),
            authorized: decision.isAuthorized
        )
    }

    if case .denied(let reason) = decision {
        fputs("[helper] rejected '\(req.cmd)' from uid=\(peer.uid) pid=\(peer.pid): \(reason)\n", stderr)
        return HelperControlResponse(ok: false, error: "Unauthorized: \(reason)")
    }

    if let versionError = HelperProtocol.validateVersion(req.version, cmd: req.cmd) {
        return HelperControlResponse(ok: false, error: versionError, version: HelperProtocol.version)
    }

    let peerPid = peer.pid
    switch req.cmd {

    case "start":
        guard let socksPort = req.socksPort, (1024...65535).contains(socksPort) else {
            return HelperControlResponse(ok: false, error: "Invalid SOCKS5 port")
        }
        guard let vpsIP = req.vpsIP?.trimmingCharacters(in: .whitespacesAndNewlines), isValidIP(vpsIP) else {
            return HelperControlResponse(ok: false, error: "Invalid VPS IP address")
        }
        guard FileManager.default.isExecutableFile(atPath: hevInstalledPath),
              FileManager.default.isExecutableFile(atPath: vpnHelperShPath) else {
            return HelperControlResponse(ok: false, error: "Installed helper binaries missing under \(helperInstallDir)")
        }

        let runId = (req.runId?.isEmpty == false ? req.runId : nil) ?? UUID().uuidString
        let validatedBypass = (req.bypassCidrs ?? []).compactMap(normalizeCIDR)
        let validatedProxy = (req.proxyCidrs ?? []).compactMap(normalizeCIDR)
        let validatedDns = (req.dnsServers ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { isValidIP($0) }
        let dnsArg = (validatedDns.isEmpty ? ["1.1.1.1", "8.8.8.8"] : validatedDns).joined(separator: " ")
        let hevConfig = req.hevConfig ?? .default
        let keepPf = (req.enableSystemKillSwitch == true) || (req.preserveKillSwitch == true)

        return lifecycleQueue.sync {
            // A new start supersedes whatever run is active, whoever owns it.
            _ = state.stopActive(expectedRunId: nil, force: true, preserveKillSwitch: keepPf)
            if keepPf {
                // Protection moves to this run before anything can fail, so the client that
                // sent this start can always release it with its run ID.
                state.takePfOwnership(runId: runId, appPid: peerPid)
            }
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
                var env = ProcessInfo.processInfo.environment
                env["HEV_MTU"] = "\(hevConfig.mtu)"
                env["HEV_MULTI_QUEUE"] = hevConfig.multiQueue ? "true" : "false"
                env["HEV_TASK_STACK_SIZE"] = "\(hevConfig.taskStackSize)"
                env["HEV_TCP_BUFFER_SIZE"] = "\(hevConfig.tcpBufferSize)"
                env["HEV_CONNECT_TIMEOUT"] = "\(hevConfig.connectTimeoutMs)"
                env["HEV_RW_TIMEOUT"] = "\(hevConfig.readWriteTimeoutMs)"
                env["ROUTE_BATCH_TOOL"] = "\(helperInstallDir)/SwiftSshVPNHelper"
                proc.environment = env
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice

                try proc.run()
                state.setActive(runId: runId, runDir: runDir, process: proc, appPid: peerPid)

                if req.enableSystemKillSwitch == true {
                    if let pfErr = state.enableSystemKillSwitch(
                        vpsIP: vpsIP,
                        sshPort: req.sshPort ?? 22,
                        utunInterface: nil,
                        bypassCidrs: validatedBypass
                    ) {
                        _ = state.stopActive(expectedRunId: runId, preserveKillSwitch: true)
                        return HelperControlResponse(ok: false, error: pfErr, runId: runId)
                    }
                }

                return HelperControlResponse(ok: true, runDir: runDir, runId: runId)
            } catch {
                if !keepPf {
                    state.disableSystemKillSwitch()
                }
                return HelperControlResponse(ok: false, error: error.localizedDescription, runId: runId)
            }
        }

    case "poll":
        guard let (activeRunId, dir) = state.currentSession(requestedRunId: req.runId) else {
            return HelperControlResponse(ok: true, runId: req.runId, status: "stopped", logDelta: "", nextOffset: req.offset ?? 0)
        }
        let status = (try? String(contentsOfFile: "\(dir)/status", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "starting"
        if let utunIf = PfKillSwitchPolicy.utunInterface(fromStatus: status),
           state.needsUtunKillSwitchSync(runId: activeRunId, utunInterface: utunIf) {
            lifecycleQueue.sync {
                state.bindUtunInterfaceIfNeeded(runId: activeRunId, utunInterface: utunIf)
            }
        }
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
        return HelperControlResponse(ok: true, runDir: dir, runId: activeRunId, status: status, logDelta: delta, nextOffset: nextOffset)

    case "killswitch":
        return lifecycleQueue.sync {
            let block = req.block == true
            guard state.killSwitchChangeAllowed(block: block, requestedRunId: req.runId) else {
                return HelperControlResponse(
                    ok: false,
                    error: "Kill switch change refused: run \(req.runId ?? "(none)") does not own protection",
                    runId: req.runId,
                    status: HelperStatus.superseded
                )
            }
            if block {
                guard let vpsIP = req.vpsIP?.trimmingCharacters(in: .whitespacesAndNewlines), isValidIP(vpsIP) else {
                    return HelperControlResponse(ok: false, error: "Invalid VPS IP for kill switch")
                }
                let validatedBypass = (req.bypassCidrs ?? []).compactMap(normalizeCIDR)
                if let err = state.enableSystemKillSwitch(
                    vpsIP: vpsIP,
                    sshPort: req.sshPort ?? 22,
                    utunInterface: state.currentUtunInterface(),
                    bypassCidrs: validatedBypass
                ) {
                    return HelperControlResponse(ok: false, error: err, runId: req.runId)
                }
                if let runId = req.runId {
                    state.takePfOwnership(runId: runId, appPid: peerPid)
                }
                return HelperControlResponse(ok: true, runId: req.runId, status: "blocking")
            } else {
                state.disableSystemKillSwitch()
                return HelperControlResponse(ok: true, runId: req.runId, status: "unblocked")
            }
        }

    case "stop":
        return lifecycleQueue.sync {
            let outcome = state.stopActive(
                expectedRunId: req.runId,
                preserveKillSwitch: req.preserveKillSwitch == true
            )
            switch outcome {
            case .stopped:
                return HelperControlResponse(ok: true, runId: req.runId, status: "stopped")
            case .alreadyStopped:
                return HelperControlResponse(ok: true, runId: req.runId, status: "already_stopped")
            case .stopTimedOut(let reason):
                return HelperControlResponse(ok: true, error: reason, runId: req.runId, status: "stop_timed_out")
            case .superseded:
                return HelperControlResponse(ok: true, runId: req.runId, status: HelperStatus.superseded)
            case .noActiveOwner:
                return HelperControlResponse(ok: true, runId: req.runId, status: "already_stopped")
            }
        }

    case "refresh_routes":
        // Asks the running vpn-helper.sh to rebuild its bypass routes and DNS bindings on the
        // current network. Only the run the client names may be refreshed.
        guard let session = state.currentSession(requestedRunId: req.runId),
              HelperRunOwnership.routeRefreshAllowed(requestedRunId: req.runId, activeRunId: session.runId) else {
            return HelperControlResponse(ok: false, error: "No active run \(req.runId ?? "(none)") to refresh", runId: req.runId, status: "stopped")
        }
        FileManager.default.createFile(atPath: "\(session.runDir)/refresh_routes", contents: Data())
        return HelperControlResponse(ok: true, runId: session.runId, status: "refresh_requested")

    case "move_vps":
        // Asks the running vpn-helper.sh to route another VPS around the tunnel, and waits for
        // its answer. The tunnel, its routes and DNS stay up. Not on the lifecycle queue, so a
        // stop does not wait for it.
        guard let vpsIP = req.vpsIP?.trimmingCharacters(in: .whitespacesAndNewlines), isValidIP(vpsIP) else {
            return HelperControlResponse(ok: false, error: "Invalid VPS IP address")
        }
        guard let session = state.currentSession(requestedRunId: req.runId),
              HelperRunOwnership.routeRefreshAllowed(requestedRunId: req.runId, activeRunId: session.runId) else {
            return HelperControlResponse(ok: false, error: "No active run \(req.runId ?? "(none)") to move", runId: req.runId, status: "stopped")
        }
        let movedFile = "\(session.runDir)/vps_moved"
        try? FileManager.default.removeItem(atPath: movedFile)
        do {
            try vpsIP.write(toFile: "\(session.runDir)/vps_move", atomically: true, encoding: .utf8)
        } catch {
            return HelperControlResponse(ok: false, error: error.localizedDescription, runId: session.runId)
        }
        let moveDeadline = Date().addingTimeInterval(HelperSocket.vpsMoveWaitSeconds)
        while Date() < moveDeadline {
            let answer = try? String(contentsOfFile: movedFile, encoding: .utf8)
            if let added = HelperRunOwnership.vpsMoveResult(answer, vpsIP: vpsIP) {
                return added
                    ? HelperControlResponse(ok: true, runId: session.runId, status: "moved")
                    : HelperControlResponse(ok: false, error: "No route to \(vpsIP) could be added", runId: session.runId)
            }
            usleep(50_000)
        }
        return HelperControlResponse(ok: false, error: "The helper did not move the VPS route in time", runId: session.runId)

    default:
        return HelperControlResponse(ok: false, error: "Unsupported helper command")
    }
}

private func runDaemon() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let state = HelperDaemonState()
    state.recoverAtStartup()

    signal(SIGTERM, SIG_IGN)
    let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
    sigTermSrc.setEventHandler {
        // Runs on the lifecycle queue so shutdown waits for any in-flight start, stop, or
        // kill-switch change, and nothing queued after it can run before the process exits.
        lifecycleQueue.sync {
            // The run itself still stops: launchd ends the daemon's process group anyway.
            // While the app that owns protection is alive, PF stays loaded and the journal
            // keeps the owner, so the next daemon keeps protection and the app's repair
            // starts its replacement behind it.
            let keepPf = state.keepKillSwitchOnShutdown()
            if keepPf {
                fputs("[helper] Stopping with the app still connected; keeping the kill switch for the next daemon\n", stderr)
            }
            _ = state.stopActive(expectedRunId: nil, force: true, preserveKillSwitch: keepPf)
            unlink(socketPath)
            exit(0)
        }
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

    // Bounds in-flight handlers so a burst of connections cannot exhaust the global thread pool
    // and starve legitimate `stop`/`poll` requests.
    let clientSlots = DispatchSemaphore(value: HelperSocket.maxConcurrentClients)

    while true {
        let clientFd = Darwin.accept(fd, nil, nil)
        if clientFd < 0 {
            if errno == EINTR { continue }
            usleep(10_000)
            continue
        }
        guard clientSlots.wait(timeout: .now() + .milliseconds(250)) == .success else {
            fputs("[helper] shedding connection: \(HelperSocket.maxConcurrentClients) handlers already in flight\n", stderr)
            Darwin.close(clientFd)
            continue
        }
        DispatchQueue.global(qos: .userInitiated).async {
            defer { clientSlots.signal() }
            handleClient(fd: clientFd, state: state)
        }
    }
}

/// `--routes add|delete --file PATH [--gateway IP]`: adds or deletes every prefix in PATH
/// through one `PF_ROUTE` socket. `vpn-helper.sh` uses it for split-tunnel bypass routes,
/// which otherwise cost one `/sbin/route` process launch per prefix (about 5,500 for the
/// China list). Prints one summary line.
///
/// Exit status: 0 when every route was applied (an existing route on add, or a missing route
/// on delete, counts as applied), 2 when some routes failed, 1 when nothing could be done.
/// Requires root to write routes; it grants nothing to an unprivileged caller.
private func runRouteBatch(arguments: [String]) -> Never {
    func value(after flag: String) -> String? {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }
    let usage = "Usage: SwiftSshVPNHelper --routes add|delete --file PATH [--gateway IP]\n"
    guard let opText = value(after: "--routes"),
          let file = value(after: "--file") else {
        fputs(usage, stderr)
        exit(1)
    }
    let operation: RouteMessage.Operation
    switch opText {
    case "add": operation = .add
    case "delete": operation = .delete
    default:
        fputs(usage, stderr)
        exit(1)
    }

    var gateway: (family: RouteCIDR.Family, bytes: [UInt8])?
    if let gwText = value(after: "--gateway") {
        guard let parsed = RouteAddress.parse(gwText) else {
            fputs("route batch: invalid gateway \(gwText)\n", stderr)
            exit(1)
        }
        gateway = parsed
    }
    if operation == .add, gateway == nil {
        fputs("route batch: add requires --gateway\n", stderr)
        exit(1)
    }
    guard let text = try? String(contentsOfFile: file, encoding: .utf8) else {
        fputs("route batch: cannot read \(file)\n", stderr)
        exit(1)
    }
    var routes = RouteCIDR.parseList(text)
    if let gateway {
        routes = routes.filter { $0.family == gateway.family }
    }

    let sock = socket(PF_ROUTE, SOCK_RAW, 0)
    guard sock >= 0 else {
        fputs("route batch: cannot open routing socket: \(String(cString: strerror(errno)))\n", stderr)
        exit(1)
    }
    // Replies to our own writes are not needed; errors come back from write() itself.
    shutdown(sock, SHUT_RD)
    defer { close(sock) }

    let started = DispatchTime.now().uptimeNanoseconds
    var applied = 0
    var alreadyInPlace = 0
    var failed = 0
    var firstError: String?
    var sequence: Int32 = 0
    for route in routes {
        sequence &+= 1
        guard let message = RouteMessage.build(
            operation,
            destination: route,
            gateway: gateway?.bytes,
            sequence: sequence
        ) else {
            failed += 1
            continue
        }
        var attemptsLeft = 3
        while true {
            let written = message.withUnsafeBytes { Darwin.write(sock, $0.baseAddress, $0.count) }
            if written == message.count {
                applied += 1
                break
            }
            let err = errno
            if (operation == .add && err == EEXIST) || (operation == .delete && err == ESRCH) {
                alreadyInPlace += 1
                break
            }
            if err == ENOBUFS && attemptsLeft > 0 {
                attemptsLeft -= 1
                usleep(2_000)
                continue
            }
            failed += 1
            if firstError == nil {
                firstError = String(cString: strerror(err))
            }
            break
        }
    }
    let elapsedMs = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
    var summary = "route batch \(opText): \(routes.count) prefixes (\(applied) applied, \(alreadyInPlace) already in place, \(failed) failed) in \(elapsedMs) ms"
    if let firstError {
        summary += "; first error: \(firstError)"
    }
    print(summary)
    exit(failed == 0 ? 0 : 2)
}

if CommandLine.arguments.contains("--routes") {
    runRouteBatch(arguments: CommandLine.arguments)
} else if CommandLine.arguments.contains("--daemon") {
    runDaemon()
} else {
    fputs("Usage: SwiftSshVPNHelper --daemon | --routes add|delete --file PATH [--gateway IP]\n", stderr)
    exit(1)
}
