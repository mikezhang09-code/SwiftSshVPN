import Foundation
import Darwin
import CryptoKit
import HelperAuthorization

enum PrivilegedHelperStatus: Equatable {
    case installedAndCurrent
    case needsUpdate(String)
    case notInstalled

    var label: String {
        switch self {
        case .installedAndCurrent:
            return "Privileged Helper Ready (No Password Prompts)"
        case .needsUpdate(let reason):
            return "Helper Update Needed (\(reason))"
        case .notInstalled:
            return "Privileged Helper Not Installed"
        }
    }

    var isReady: Bool {
        if case .installedAndCurrent = self { return true }
        return false
    }
}

/// Manages full-VPN privilege execution through the one-time installed root LaunchDaemon
/// (`com.swiftsshvpn.helper`) over a root-owned Unix socket (`/var/run/com.swiftsshvpn.helper.sock`),
/// eliminating repeated admin password prompts and isolating root configs from user-writable dirs.
final class TunnelHelperClient: @unchecked Sendable {
    static let daemonLabel = "com.swiftsshvpn.helper"
    static let socketPath = "/var/run/com.swiftsshvpn.helper.sock"
    static let installDir = "/Library/PrivilegedHelperTools/com.swiftsshvpn.helper"
    static let plistPath = "/Library/LaunchDaemons/com.swiftsshvpn.helper.plist"
    static let expectedVersion = HelperProtocol.version

    private let lock = NSLock()
    private var monitorTask: Task<Void, Never>?
    private var stopping = false
    private var activeRunId: String?
    /// The run this client started most recently. Kept after stop so late events and support
    /// bundles can still name the run they belonged to.
    private var lastRunId: String?
    private var pfStatus: SystemKillSwitchStatus = .notRequested
    private(set) var tailscaleExitNodePausedOnStart = false

    /// The helper run this client owns, or the one it owned last. Safe to read from any thread.
    var diagnosticsRunId: String? {
        lock.withLock { activeRunId ?? lastRunId }
    }

    /// What this client last asked of the system (PF) kill switch and how the helper answered.
    var systemKillSwitchStatus: SystemKillSwitchStatus {
        lock.withLock { pfStatus }
    }

    /// Whether PF rules loaded for this client's run may still be in place.
    var mayHoldKillSwitch: Bool {
        switch systemKillSwitchStatus {
        case .notRequested, .released: return false
        case .requestedAtStart, .armed, .blocking, .unconfirmed, .preservedForSuccessor: return true
        }
    }

    var onLog: ((String) -> Void)?
    var onUnexpectedStop: ((String) -> Void)?
    var onNetworkRefresh: ((String?) -> Void)?

    /// Parses `[helper] network refresh complete (en0/172.20.10.1)` into `"en0/172.20.10.1"`.
    static func parseNetworkRefreshFingerprint(from line: String) -> String? {
        let marker = "[helper] network refresh complete"
        guard let range = line.range(of: marker) else { return nil }
        let suffix = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        if suffix.hasPrefix("("), suffix.hasSuffix(")"), suffix.count > 2 {
            return String(suffix.dropFirst().dropLast())
        }
        return nil
    }

    static func findResource(named name: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: nil) {
            return url
        }
        if let url = Bundle.module.url(forResource: name, withExtension: nil) {
            return url
        }
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let direct = execDir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: direct.path) {
            return direct
        }
        return nil
    }

    private static func sha256Hex(of url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func daemonStatus() -> PrivilegedHelperStatus {
        guard FileManager.default.fileExists(atPath: socketPath),
              let info = try? sendSocketRequest(HelperControlRequest(version: nil, cmd: "info")),
              info.ok else {
            return FileManager.default.fileExists(atPath: plistPath)
                ? .needsUpdate("daemon not running")
                : .notInstalled
        }
        guard info.version == expectedVersion else {
            return .needsUpdate("protocol mismatch")
        }
        guard info.authorized == true else {
            return .needsUpdate("app not authorized")
        }
        if let hevUrl = findResource(named: "hev-socks5-tunnel"),
           info.hevSha256 != sha256Hex(of: hevUrl) {
            return .needsUpdate("tunnel binary updated")
        }
        if let shUrl = findResource(named: "vpn-helper.sh"),
           info.helperShSha256 != sha256Hex(of: shUrl) {
            return .needsUpdate("helper script updated")
        }
        return .installedAndCurrent
    }

    static func daemonPlistContent() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(daemonLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(installDir)/SwiftSshVPNHelper</string>
                <string>--daemon</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>ThrottleInterval</key>
            <integer>1</integer>
            <key>StandardOutPath</key>
            <string>/var/log/swiftsshvpn-helper.log</string>
            <key>StandardErrorPath</key>
            <string>/var/log/swiftsshvpn-helper.log</string>
        </dict>
        </plist>
        """
    }

    static func installShellCommand(
        helperExePath: String,
        hevBinPath: String,
        helperShPath: String,
        authPath: String,
        plistTempPath: String,
        installDirOverride: String? = nil,
        plistPathOverride: String? = nil,
        socketPathOverride: String? = nil,
        launchctlBin: String = "/bin/launchctl",
        skipChown: Bool = false
    ) -> String {
        let targetDir = installDirOverride ?? installDir
        let targetPlist = plistPathOverride ?? plistPath
        let targetSocket = socketPathOverride ?? socketPath
        let authInstallPath = "\(targetDir)/\(HelperAuthorization.recordFileName)"
        let ownerFlags = skipChown ? "" : "-o root -g wheel "
        let dirChown = skipChown ? "" : "/usr/sbin/chown root:wheel \(shellEscape(targetDir)); "
        let launchctlEsc = shellEscape(launchctlBin)
        let helperDst = "\(targetDir)/SwiftSshVPNHelper"
        let hevDst = "\(targetDir)/hev-socks5-tunnel"
        let shDst = "\(targetDir)/vpn-helper.sh"

        return """
        set -e; \
        \(launchctlEsc) bootout system/\(daemonLabel) >/dev/null 2>&1 || true; \
        unloaded=0; \
        for _ in $(seq 1 30); do \
            if ! \(launchctlEsc) print system/\(daemonLabel) >/dev/null 2>&1; then unloaded=1; break; fi; \
            /bin/sleep 0.1; \
        done; \
        if [ "$unloaded" -ne 1 ]; then echo "Timed out waiting for existing \(daemonLabel) daemon to unload" >&2; exit 1; fi; \
        /bin/rm -f \(shellEscape(targetSocket)); \
        /bin/mkdir -p \(shellEscape(targetDir)); \
        /bin/chmod 755 \(shellEscape(targetDir)); \
        \(dirChown)/usr/bin/install -m 755 \(ownerFlags)\(shellEscape(helperExePath)) \(shellEscape(helperDst)); \
        /usr/bin/install -m 755 \(ownerFlags)\(shellEscape(hevBinPath)) \(shellEscape(hevDst)); \
        /usr/bin/install -m 755 \(ownerFlags)\(shellEscape(helperShPath)) \(shellEscape(shDst)); \
        /usr/bin/install -m 644 \(ownerFlags)\(shellEscape(authPath)) \(shellEscape(authInstallPath)); \
        /usr/bin/install -m 644 \(ownerFlags)\(shellEscape(plistTempPath)) \(shellEscape(targetPlist)); \
        [ -x \(shellEscape(helperDst)) ]; \
        [ -x \(shellEscape(hevDst)) ]; \
        [ -x \(shellEscape(shDst)) ]; \
        [ -f \(shellEscape(authInstallPath)) ]; \
        [ -f \(shellEscape(targetPlist)) ]; \
        \(launchctlEsc) enable system/\(daemonLabel) >/dev/null 2>&1 || true; \
        bootstrapped=0; \
        for _ in 1 2 3; do \
            if \(launchctlEsc) bootstrap system \(shellEscape(targetPlist)); then bootstrapped=1; break; fi; \
            /bin/sleep 0.5; \
        done; \
        [ "$bootstrapped" -eq 1 ]
        """
    }

    static func installOrUpdateDaemon() async throws {
        guard let helperExe = findResource(named: "SwiftSshVPNHelper"),
              let hevBin = findResource(named: "hev-socks5-tunnel"),
              let helperSh = findResource(named: "vpn-helper.sh") else {
            throw NSError(
                domain: "TunnelHelperClient",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Bundled SwiftSshVPNHelper, hev-socks5-tunnel, or vpn-helper.sh not found"]
            )
        }

        let plistContent = daemonPlistContent()

        let tmpPlist = FileManager.default.temporaryDirectory
            .appendingPathComponent("com.swiftsshvpn.helper.\(UUID().uuidString.prefix(6)).plist")
        try plistContent.write(to: tmpPlist, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmpPlist) }

        // Authorize only this user and this exact app build to control the root helper.
        let authRecord = AuthorizedClientRecord(uid: getuid(), cdhash: HelperAuthorization.selfCdhash() ?? "")
        let tmpAuth = FileManager.default.temporaryDirectory
            .appendingPathComponent("com.swiftsshvpn.helper.auth.\(UUID().uuidString.prefix(6)).json")
        try HelperAuthorization.encode(authRecord).write(to: tmpAuth, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tmpAuth) }

        let shellCmd = installShellCommand(
            helperExePath: helperExe.path,
            hevBinPath: hevBin.path,
            helperShPath: helperSh.path,
            authPath: tmpAuth.path,
            plistTempPath: tmpPlist.path
        )

        let appleScript = "do shell script \"\(appleScriptEscape(shellCmd))\" with administrator privileges"
        try await runOsascript(appleScript)

        let deadline = Date().addingTimeInterval(10.0)
        var lastStatus = daemonStatus()
        while Date() < deadline {
            if lastStatus.isReady {
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            lastStatus = daemonStatus()
        }
        throw NSError(
            domain: "TunnelHelperClient",
            code: 5,
            userInfo: [NSLocalizedDescriptionKey: "Privileged helper installed but did not respond as ready (\(lastStatus.label))"]
        )
    }

    /// Removes the daemon and everything it owns. A daemon stopped while the app is connected
    /// with the system kill switch keeps PF loaded for its successor; with no successor coming,
    /// the uninstall releases the anchor and the PF token itself.
    static func uninstallShellCommand() -> String {
        let tokenFile = "/var/run/swiftsshvpn/pf_killswitch.token"
        return """
        /bin/launchctl bootout system/\(daemonLabel) >/dev/null 2>&1 || true; \
        /sbin/pfctl -a \(shellEscape(PfKillSwitchPolicy.anchorName)) -F all >/dev/null 2>&1 || true; \
        if [ -s \(tokenFile) ]; then /sbin/pfctl -X "$(/bin/cat \(tokenFile))" >/dev/null 2>&1 || true; fi; \
        /bin/rm -f \(shellEscape(plistPath)) \(shellEscape(socketPath)); \
        /bin/rm -rf \(shellEscape(installDir)) /var/run/swiftsshvpn /var/db/swiftsshvpn
        """
    }

    static func uninstallDaemon() async throws {
        let shellCmd = uninstallShellCommand()
        let appleScript = "do shell script \"\(appleScriptEscape(shellCmd))\" with administrator privileges"
        try await runOsascript(appleScript)
    }

    func start(
        socksPort: UInt16,
        vpsIP: String,
        sshPort: Int = 22,
        ipv6TcpEnabled: Bool = true,
        bypassCidrs: [String] = [],
        proxyCidrs: [String] = [],
        dnsServers: [String] = ["1.1.1.1", "8.8.8.8"],
        hevConfig: HevTunnelConfig = .default,
        enableSystemKillSwitch: Bool = false
    ) async throws -> String {
        let runId = UUID().uuidString
        lock.withLock {
            stopping = false
            activeRunId = runId
            lastRunId = runId
            pfStatus = enableSystemKillSwitch ? .requestedAtStart : .notRequested
        }
        if !Self.daemonStatus().isReady {
            onLog?("[helper] Installing/updating privileged LaunchDaemon helper (one-time admin prompt)...")
            try await Self.installOrUpdateDaemon()
        }

        let startReq = HelperControlRequest(
            cmd: "start",
            runId: runId,
            socksPort: Int(socksPort),
            vpsIP: vpsIP,
            sshPort: sshPort,
            ipv6TcpEnabled: ipv6TcpEnabled,
            bypassCidrs: bypassCidrs,
            proxyCidrs: proxyCidrs,
            dnsServers: dnsServers,
            hevConfig: hevConfig,
            enableSystemKillSwitch: enableSystemKillSwitch
        )
        let startResp = try await Self.sendSocketRequestAsync(startReq)
        guard startResp.ok else {
            // Keep `activeRunId`: the helper may have handed PF protection to this run before
            // failing, and only a stop naming this run can release it.
            throw NSError(
                domain: "TunnelHelperClient",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: startResp.error ?? "Failed to start privileged helper"]
            )
        }

        guard lock.withLock({ activeRunId == runId }) else {
            // `stop` was called while the request was out, and its own request may have reached
            // the daemon first, when there was nothing to stop yet.
            if let request = Self.stopRequest(runId: runId) {
                _ = try? await Self.sendSocketRequestAsync(request)
            }
            throw CancellationError()
        }

        tailscaleExitNodePausedOnStart = false
        var logOffset: UInt64 = 0
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let poll = try await Self.sendSocketRequestAsync(
                HelperControlRequest(cmd: "poll", runId: runId, offset: logOffset)
            )
            if let delta = poll.logDelta, !delta.isEmpty {
                for line in delta.split(separator: "\n") {
                    let text = String(line)
                    if text.contains("[helper] Temporarily paused Tailscale Exit Node") {
                        tailscaleExitNodePausedOnStart = true
                    }
                    onLog?(text)
                }
            }
            logOffset = poll.nextOffset ?? logOffset

            if let text = poll.status?.trimmingCharacters(in: .whitespacesAndNewlines) {
                if text.hasPrefix("running:") {
                    let iface = String(text.dropFirst("running:".count))
                    if enableSystemKillSwitch {
                        lock.withLock { pfStatus = .armed }
                    }
                    startMonitor(runId: runId, initialOffset: logOffset)
                    return iface
                }
                if text.hasPrefix("error:") {
                    let msg = String(text.dropFirst("error:".count))
                    _ = await stopAsync()
                    throw NSError(domain: "TunnelHelperClient", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
                }
                if text == "stopped" {
                    _ = await stopAsync()
                    throw NSError(domain: "TunnelHelperClient", code: 3, userInfo: [NSLocalizedDescriptionKey: "Tunnel helper stopped prematurely"])
                }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        _ = await stopAsync()
        throw NSError(domain: "TunnelHelperClient", code: 4, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for utun interface"])
    }

    func setSystemKillSwitch(
        block: Bool,
        vpsIP: String,
        sshPort: Int = 22,
        bypassCidrs: [String] = []
    ) async -> String? {
        switch await requestSystemKillSwitch(block: block, vpsIP: vpsIP, sshPort: sshPort, bypassCidrs: bypassCidrs) {
        case .confirmed:
            return nil
        case .notOwner(let reason), .failed(let reason):
            return reason
        }
    }

    /// Asks the helper to block non-tunnel traffic for this client's run, and says whether a
    /// failure can be retried or means this run no longer owns protection at all.
    func confirmSystemKillSwitch(vpsIP: String, sshPort: Int = 22, bypassCidrs: [String] = []) async -> KillSwitchConfirmation {
        await requestSystemKillSwitch(block: true, vpsIP: vpsIP, sshPort: sshPort, bypassCidrs: bypassCidrs)
    }

    private func requestSystemKillSwitch(
        block: Bool,
        vpsIP: String,
        sshPort: Int,
        bypassCidrs: [String]
    ) async -> KillSwitchConfirmation {
        let outcome: KillSwitchConfirmation
        if let runId = lock.withLock({ activeRunId }) {
            let req = HelperControlRequest(
                cmd: "killswitch",
                runId: runId,
                vpsIP: vpsIP,
                sshPort: sshPort,
                bypassCidrs: bypassCidrs,
                block: block
            )
            do {
                let resp = try await Self.sendSocketRequestAsync(req)
                outcome = Self.killSwitchConfirmation(from: resp)
            } catch {
                outcome = .failed(error.localizedDescription)
            }
        } else {
            outcome = .notOwner("No helper run owns the system kill switch")
        }
        lock.withLock {
            switch outcome {
            case .confirmed:
                pfStatus = block ? .blocking : .released
            case .notOwner(let reason), .failed(let reason):
                pfStatus = .unconfirmed(reason)
            }
        }
        return outcome
    }

    /// Reads the helper's answer to a `killswitch` request. A refusal marked superseded means
    /// the run no longer owns protection (the daemon restarted or another run took over), so
    /// asking again cannot succeed.
    static func killSwitchConfirmation(from resp: HelperControlResponse) -> KillSwitchConfirmation {
        if resp.ok { return .confirmed }
        let reason = resp.error ?? "Helper rejected kill switch update"
        return resp.status == HelperStatus.superseded ? .notOwner(reason) : .failed(reason)
    }

    /// Asks the helper to rebuild the run's bypass routes and DNS bindings on the current
    /// network. Returns nil on success, or why the request failed.
    func requestRouteRefresh() async -> String? {
        guard let runId = lock.withLock({ activeRunId }) else {
            return "No active helper run"
        }
        do {
            let resp = try await Self.sendSocketRequestAsync(HelperControlRequest(cmd: "refresh_routes", runId: runId))
            return resp.ok ? nil : (resp.error ?? "Helper rejected the route refresh")
        } catch {
            return error.localizedDescription
        }
    }

    /// Asks the helper to route `vpsIP` around the tunnel instead of the VPS it started with,
    /// while utun, its routes and DNS stay up. Returns nil once the route is in place, or why
    /// it is not.
    func moveVpsRoute(to vpsIP: String) async -> String? {
        guard let runId = lock.withLock({ activeRunId }) else {
            return "No active helper run"
        }
        do {
            let resp = try await Self.sendSocketRequestAsync(HelperControlRequest(cmd: "move_vps", runId: runId, vpsIP: vpsIP))
            return resp.ok ? nil : (resp.error ?? "Helper rejected the VPS route change")
        } catch {
            return error.localizedDescription
        }
    }

    /// Stops watching the run without stopping it, before another client's start replaces it.
    /// `stop` still works afterwards, and changes nothing once the run has been replaced.
    func stopWatching() {
        let monitor = lock.withLock { () -> Task<Void, Never>? in
            stopping = true
            let m = monitorTask
            monitorTask = nil
            return m
        }
        monitor?.cancel()
    }

    /// Stop requests sent and not answered yet, from every client. A new connection waits for
    /// them: until the helper has removed the old run's routes, a connection to the next VPS
    /// goes into the old tunnel and is reset there (round 21).
    static let pendingStops = PendingWork()

    /// Non-blocking helper stop for synchronous callers (e.g. `disconnectSync` on the main actor):
    /// cancels the poll monitor immediately and performs the Unix-socket `stop` request in the
    /// background so the UI can never freeze behind an unresponsive helper.
    func stop() {
        let (monitor, runId) = lock.withLock { () -> (Task<Void, Never>?, String?) in
            stopping = true
            let m = monitorTask
            monitorTask = nil
            let r = activeRunId
            activeRunId = nil
            return (m, r)
        }
        monitor?.cancel()
        // Without a run ID this client owns nothing; an unscoped stop could tear down a
        // successor run started by another client.
        guard let request = Self.stopRequest(runId: runId) else { return }
        lock.withLock {
            if pfStatus != .notRequested { pfStatus = .released }
        }
        Self.pendingStops.begin()
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? Self.sendSocketRequest(request)
            Self.pendingStops.end()
        }
    }

    /// The `stop` request for `runId`, or nil when there is no run to stop.
    static func stopRequest(runId: String?, preserveKillSwitch: Bool = false) -> HelperControlRequest? {
        guard let runId, !runId.isEmpty else { return nil }
        return HelperControlRequest(cmd: "stop", runId: runId, preserveKillSwitch: preserveKillSwitch)
    }

    /// Maps a `stop` response to its outcome.
    static func stopOutcome(from resp: HelperControlResponse) -> HelperStopOutcome {
        switch resp.status ?? "" {
        case "already_stopped":
            return .alreadyStopped
        case HelperStatus.superseded:
            return .superseded
        case "stop_timed_out":
            return .stopTimedOut(resp.error ?? "Helper stop timed out")
        default:
            return resp.ok ? .stopped : .stopTimedOut(resp.error ?? "Helper stop error")
        }
    }

    static let maxConsecutivePollFailures = 4
    static let maxPollFailureWindowSeconds: TimeInterval = 3.0

    static func shouldReportHeartbeatLoss(
        consecutiveFailures: Int,
        firstFailureAt: Date?,
        now: Date = Date()
    ) -> Bool {
        if consecutiveFailures >= maxConsecutivePollFailures {
            return true
        }
        if let firstFailureAt, consecutiveFailures > 0,
           now.timeIntervalSince(firstFailureAt) >= maxPollFailureWindowSeconds {
            return true
        }
        return false
    }

    @discardableResult
    func stopAsync(preserveKillSwitch: Bool = false) async -> HelperStopOutcome {
        let (monitor, runId) = lock.withLock { () -> (Task<Void, Never>?, String?) in
            stopping = true
            let m = monitorTask
            monitorTask = nil
            let r = activeRunId
            activeRunId = nil
            return (m, r)
        }
        monitor?.cancel()
        guard let request = Self.stopRequest(runId: runId, preserveKillSwitch: preserveKillSwitch) else {
            return .noActiveOwner
        }
        lock.withLock {
            if pfStatus != .notRequested {
                pfStatus = preserveKillSwitch ? .preservedForSuccessor : .released
            }
        }
        do {
            let resp = try await Self.sendSocketRequestAsync(request)
            return Self.stopOutcome(from: resp)
        } catch {
            return .stopTimedOut(error.localizedDescription)
        }
    }

    private func startMonitor(runId: String, initialOffset: UInt64) {
        let existing = lock.withLock { () -> Task<Void, Never>? in
            let old = monitorTask
            monitorTask = nil
            return old
        }
        existing?.cancel()
        var lastOffset = initialOffset
        var consecutiveFailures = 0
        var firstFailureAt: Date?

        let task = Task.detached { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, !Task.isCancelled else { return }

                do {
                    let poll = try await Self.sendSocketRequestAsync(
                        HelperControlRequest(cmd: "poll", runId: runId, offset: lastOffset)
                    )
                    if !poll.ok {
                        let message = poll.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "helper poll failed"
                        if message.hasPrefix("Unauthorized") || message.contains("mismatch") {
                            let isStopping = self.lock.withLock { self.stopping }
                            if !isStopping {
                                self.onUnexpectedStop?("error:\(message)")
                            }
                            return
                        }
                        consecutiveFailures += 1
                        let now = Date()
                        if firstFailureAt == nil { firstFailureAt = now }
                        if Self.shouldReportHeartbeatLoss(
                            consecutiveFailures: consecutiveFailures,
                            firstFailureAt: firstFailureAt,
                            now: now
                        ) {
                            let isStopping = self.lock.withLock { self.stopping }
                            if !isStopping {
                                self.onUnexpectedStop?("error:\(message)")
                            }
                            return
                        }
                        continue
                    }

                    consecutiveFailures = 0
                    firstFailureAt = nil
                    if let delta = poll.logDelta, !delta.isEmpty {
                        for line in delta.split(separator: "\n") {
                            let text = String(line)
                            self.onLog?(text)
                            if text.contains("[helper] network refresh complete") {
                                self.onNetworkRefresh?(Self.parseNetworkRefreshFingerprint(from: text))
                            } else if text.contains("[helper] Temporarily paused Tailscale Exit Node") {
                                self.onNetworkRefresh?(nil)
                            }
                        }
                    }
                    lastOffset = poll.nextOffset ?? lastOffset

                    let isStopping = self.lock.withLock { self.stopping }
                    if let status = poll.status?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !isStopping,
                       (status == "stopped" || status.hasPrefix("error:")) {
                        self.onUnexpectedStop?(status)
                        return
                    }
                } catch {
                    if Task.isCancelled { return }
                    let isStopping = self.lock.withLock { self.stopping }
                    if isStopping { return }

                    consecutiveFailures += 1
                    let now = Date()
                    if firstFailureAt == nil { firstFailureAt = now }
                    if Self.shouldReportHeartbeatLoss(
                        consecutiveFailures: consecutiveFailures,
                        firstFailureAt: firstFailureAt,
                        now: now
                    ) {
                        self.onUnexpectedStop?("error:Helper heartbeat lost (\(error.localizedDescription))")
                        return
                    }
                }
            }
        }
        lock.withLock {
            monitorTask = task
        }
    }

    static func defaultTimeoutSeconds(forCommand cmd: String) -> TimeInterval {
        switch cmd {
        case "start":
            return 12.0
        case "stop", "killswitch":
            return 8.0
        case "move_vps":
            return HelperSocket.vpsMoveWaitSeconds + 2
        default:
            return 4.0
        }
    }

    private static func sendSocketRequestAsync(
        _ req: HelperControlRequest,
        timeoutSeconds: TimeInterval? = nil
    ) async throws -> HelperControlResponse {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: try sendSocketRequest(req, timeoutSeconds: timeoutSeconds))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    static func sendSocketRequest(
        _ req: HelperControlRequest,
        socketPath path: String = socketPath,
        timeoutSeconds: TimeInterval? = nil
    ) throws -> HelperControlResponse {
        let effectiveTimeout = max(0.05, timeoutSeconds ?? defaultTimeoutSeconds(forCommand: req.cmd))
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "TunnelHelperClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Unix socket creation failed"])
        }
        defer { Darwin.close(fd) }

        // Bound client send/receive operations so a wedged helper cannot freeze disconnectSync,
        // and set SO_NOSIGPIPE so writing to a closed daemon socket returns EPIPE.
        HelperSocket.applyIoTimeouts(fd: fd, seconds: effectiveTimeout)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = path.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
                strncpy(dst, cstr, maxLen - 1)
            }
        }

        let connRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connRes == 0 else {
            throw NSError(domain: "TunnelHelperClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Helper daemon unavailable (errno \(errno))"])
        }

        var encoded = try JSONEncoder().encode(req)
        encoded.append(0x0a)
        var sent = 0
        var writeErrno: Int32 = 0
        encoded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while sent < encoded.count {
                let w = Darwin.write(fd, base.advanced(by: sent), encoded.count - sent)
                if w > 0 { sent += w }
                else if errno == EINTR { continue }
                else {
                    writeErrno = errno
                    break
                }
            }
        }
        guard sent == encoded.count else {
            throw NSError(
                domain: "TunnelHelperClient",
                code: Int(writeErrno),
                userInfo: [NSLocalizedDescriptionKey: "Failed to write request to helper daemon (errno \(writeErrno))"]
            )
        }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        var readErrno: Int32 = 0
        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                responseData.append(contentsOf: buf[..<n])
                if responseData.contains(0x0a) { break }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                readErrno = errno
                break
            }
        }
        if let nl = responseData.firstIndex(of: 0x0a) {
            responseData = responseData[..<nl]
        }
        guard !responseData.isEmpty else {
            if readErrno == EAGAIN || readErrno == EWOULDBLOCK {
                let secsText = effectiveTimeout >= 1.0
                    ? "\(Int(effectiveTimeout.rounded()))s"
                    : String(format: "%.1fs", effectiveTimeout)
                throw NSError(
                    domain: "TunnelHelperClient",
                    code: Int(readErrno),
                    userInfo: [NSLocalizedDescriptionKey: "Helper daemon timed out after \(secsText) waiting for '\(req.cmd)' response"]
                )
            }
            if readErrno != 0 {
                throw NSError(
                    domain: "TunnelHelperClient",
                    code: Int(readErrno),
                    userInfo: [NSLocalizedDescriptionKey: "Failed reading helper '\(req.cmd)' response (errno \(readErrno))"]
                )
            }
            throw NSError(
                domain: "TunnelHelperClient",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Helper daemon closed the connection without a response"]
            )
        }
        return try JSONDecoder().decode(HelperControlResponse.self, from: responseData)
    }

    private static func runOsascript(_ script: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", script]
                let errPipe = Pipe()
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        cont.resume()
                    } else {
                        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                        let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            ?? "Administrator authorization cancelled"
                        cont.resume(throwing: NSError(domain: "TunnelHelperClient", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg]))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private static func shellEscape(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

/// The helper's answer when a run asks it to block non-tunnel traffic.
enum KillSwitchConfirmation: Equatable, Sendable {
    /// PF is blocking.
    case confirmed
    /// This run no longer owns protection (no run, daemon restarted, or superseded); asking
    /// again through this run cannot succeed.
    case notOwner(String)
    /// The request failed or timed out; it may succeed if asked again.
    case failed(String)
}

/// The client's view of the system (PF) kill switch, for diagnostics. The helper is the
/// authority; this records what was requested and what it answered.
enum SystemKillSwitchStatus: Equatable, Sendable, CustomStringConvertible {
    /// The profile does not use the system kill switch.
    case notRequested
    /// Requested in `start`, which has not finished yet.
    case requestedAtStart
    /// The helper started with PF protection loaded; traffic flows through the tunnel.
    case armed
    /// The helper confirmed it is blocking non-tunnel traffic (recovery in progress).
    case blocking
    /// The last request failed; protection is not confirmed.
    case unconfirmed(String)
    /// Stopped with protection kept for a replacement run.
    case preservedForSuccessor
    /// Stopped and protection released.
    case released

    var description: String {
        switch self {
        case .notRequested: return "not_requested"
        case .requestedAtStart: return "requested_at_start"
        case .armed: return "armed"
        case .blocking: return "blocking"
        case .unconfirmed(let reason): return "unconfirmed: \(reason)"
        case .preservedForSuccessor: return "preserved_for_successor"
        case .released: return "released"
        }
    }
}
