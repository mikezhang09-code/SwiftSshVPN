import Foundation
import SwiftUI
import Network
import AppKit

enum VPNState: Equatable {
    case disconnected
    case connecting(String)
    case reconnecting(String)
    case connected(utunName: String?, remoteIP: String, socksPort: Int)
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .connecting, .reconnecting:
            return true
        default:
            return false
        }
    }

    var statusText: String {
        switch self {
        case .disconnected:
            return "Disconnected"
        case .connecting(let step):
            return step
        case .reconnecting(let step):
            return "Reconnecting: \(step)"
        case .connected(let utunName, let remoteIP, let socksPort):
            if let utunName {
                return "VPN Active (\(utunName)) → \(remoteIP)"
            }
            return "SOCKS5 Active (127.0.0.1:\(socksPort)) → \(remoteIP)"
        case .error(let msg):
            return "Error: \(msg)"
        }
    }
}

struct HostKeyPrompt: Identifiable {
    let id = UUID()
    let hostname: String
    let port: Int
    let fingerprint: String
    let mismatch: Bool
    let continuation: CheckedContinuation<Bool, Never>
}

struct SecretPrompt: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let continuation: CheckedContinuation<String?, Never>
}

struct SshTerminalLaunchSpec {
    let profileId: UUID
    let displayTarget: String
    let executable: String
    let args: [String]
    let environment: [String]
    let shellCommandPreview: String
    let isMultiplexed: Bool
    let askpassDir: URL?
}

@MainActor
final class VPNManager: ObservableObject, VpnSessionDelegate {
    @Published var state: VPNState = .disconnected
    @Published var activeConnections: Int = 0
    @Published var bytesSent: UInt64 = 0
    @Published var bytesReceived: UInt64 = 0
    @Published var logs: [String] = []

    @Published var hostKeyPrompt: HostKeyPrompt?
    @Published var secretPrompt: SecretPrompt?
    @Published var activeForwardIds: Set<UUID> = []
    @Published var isTestingTunnel = false
    @Published var tunnelTestResult: String?
    @Published var activeHttpPort: Int?
    @Published var systemProxyActive = false
    @Published var helperStatus: PrivilegedHelperStatus = TunnelHelperClient.daemonStatus()
    @Published var isUpdatingHelper = false

    let store: ProfileStore

    private var sshSession: SocketSession?
    private var openSshProcesses: [OpenSshTunnelProcess] = []
    private var openSshPool: OpenSshPortPool?
    private var tunnelTransport: TunnelTransport?
    private var socksServer: Socks5Server?
    private var httpProxyServer: HttpProxyServer?
    private let systemProxyManager = SystemProxyManager()
    private var portForwarders: [UUID: LocalPortForwarder] = [:]
    private var tunnelHelper: TunnelHelperClient?
    private var activeProfile: VPNProfile?
    private var activeRemoteIP: String?
    private var activeUtunName: String?
    private var activeOpenSshConfig: ActiveOpenSshConfig?
    private var isReconnecting = false
    private var reconnectTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var wakeObserver: NSObjectProtocol?
    private var lastPathSummary: String = ""
    private var connectionAttemptId = UUID()
    private let probeQueue = DispatchQueue(label: "com.swiftsshvpn.probe", qos: .userInitiated)

    init(store: ProfileStore) {
        self.store = store
    }

    func connect(profile: VPNProfile) {
        guard !state.isBusy, !state.isConnected else { return }
        guard !profile.hostname.trimmingCharacters(in: .whitespaces).isEmpty else {
            state = .error("Hostname is empty")
            return
        }

        disconnectSync(nextState: .connecting("Connecting to \(profile.hostname)..."))
        let attemptId = UUID()
        connectionAttemptId = attemptId
        activeProfile = profile
        bytesSent = 0
        bytesReceived = 0
        activeConnections = 0
        appendLog("Starting \(profile.proxyMode.rawValue) for \(profile.username)@\(profile.hostname):\(profile.port)")

        if let direct = directOpenSshCandidate(for: profile) {
            Task { @MainActor in
                await self.connectDirectOpenSsh(profile: profile, candidate: direct, attemptId: attemptId)
            }
        } else {
            startLibsshSetup(profile: profile)
        }
    }

    func refreshHelperStatus() {
        helperStatus = TunnelHelperClient.daemonStatus()
    }

    func installPrivilegedHelper() {
        guard !isUpdatingHelper else { return }
        isUpdatingHelper = true
        Task { @MainActor in
            defer {
                self.isUpdatingHelper = false
                self.refreshHelperStatus()
            }
            do {
                try await TunnelHelperClient.installOrUpdateDaemon()
                self.appendLog("[helper] Privileged LaunchDaemon installed (future Full VPN connects require no password)")
            } catch {
                self.appendLog("[helper] Privileged helper install failed: \(error.localizedDescription)")
            }
        }
    }

    func uninstallPrivilegedHelper() {
        guard !isUpdatingHelper else { return }
        isUpdatingHelper = true
        Task { @MainActor in
            defer {
                self.isUpdatingHelper = false
                self.refreshHelperStatus()
            }
            do {
                try await TunnelHelperClient.uninstallDaemon()
                self.appendLog("[helper] Privileged LaunchDaemon uninstalled")
            } catch {
                self.appendLog("[helper] Privileged helper uninstall failed: \(error.localizedDescription)")
            }
        }
    }

    private struct DirectOpenSshCandidate {
        let keyPath: String?
        let secret: String?
        let allowPubkeyAgent: Bool
        let strictHostKeyChecking: Bool
    }

    private struct ActiveOpenSshConfig {
        let hostname: String
        let port: Int
        let username: String
        let keyPath: String?
        let secret: String?
        let strictHostKeyChecking: Bool
        let forceIPv4: Bool
        let allowPubkeyAgent: Bool
        let poolSize: Int
        let proxyJump: String
        let identityAgent: String
    }

    private func directOpenSshCandidate(for profile: VPNProfile) -> DirectOpenSshCandidate? {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh") else { return nil }
        let hasJump = !profile.proxyJump.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAgent = !profile.identityAgent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        switch profile.authMode {
        case .password:
            let pw = store.password(for: profile)
            guard !pw.isEmpty else { return nil }
            return DirectOpenSshCandidate(
                keyPath: nil,
                secret: pw,
                allowPubkeyAgent: false,
                strictHostKeyChecking: !hasJump
            )
        case .sshKey:
            let passphrase = store.passphrase(for: profile)
            if !profile.privateKeyPath.isEmpty {
                let keyPath = SshConfigParser.expandPath(profile.privateKeyPath)
                guard FileManager.default.fileExists(atPath: keyPath) else {
                    if hasAgent || hasJump {
                        return DirectOpenSshCandidate(keyPath: nil, secret: nil, allowPubkeyAgent: true, strictHostKeyChecking: false)
                    }
                    return nil
                }
                let isSk = SshKeyDiscovery.isSecurityKeyFile(path: keyPath)
                if passphrase.isEmpty && !isSk && SshKeyDiscovery.keyFileRequiresPassphrase(path: keyPath) && !hasAgent && SshKeyDiscovery.detectedAgentSocket() == nil {
                    return nil
                }
                return DirectOpenSshCandidate(
                    keyPath: keyPath,
                    secret: passphrase.isEmpty ? nil : passphrase,
                    allowPubkeyAgent: hasAgent,
                    strictHostKeyChecking: !hasJump && !hasAgent && !isSk
                )
            }
            if hasAgent || SshKeyDiscovery.detectedAgentSocket() != nil {
                return DirectOpenSshCandidate(
                    keyPath: nil,
                    secret: nil,
                    allowPubkeyAgent: true,
                    strictHostKeyChecking: !hasJump && !hasAgent
                )
            }
            if let first = SshKeyDiscovery.discoverPrivateKeys().first {
                guard FileManager.default.fileExists(atPath: first) else { return nil }
                let isSk = SshKeyDiscovery.isSecurityKeyFile(path: first)
                if passphrase.isEmpty && !isSk && SshKeyDiscovery.keyFileRequiresPassphrase(path: first) {
                    return nil
                }
                return DirectOpenSshCandidate(
                    keyPath: first,
                    secret: passphrase.isEmpty ? nil : passphrase,
                    allowPubkeyAgent: false,
                    strictHostKeyChecking: !hasJump && !isSk
                )
            }
            if hasJump {
                return DirectOpenSshCandidate(keyPath: nil, secret: nil, allowPubkeyAgent: true, strictHostKeyChecking: false)
            }
            return nil
        }
    }

    private func connectDirectOpenSsh(profile: VPNProfile, candidate: DirectOpenSshCandidate, attemptId: UUID) async {
        let cleanHost = profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)

        state = .connecting("Starting OpenSSH tunnel pool...")
        let resolvedIP = await resolveRemoteIP(hostname: cleanHost)
        guard connectionAttemptId == attemptId else { return }
        let remoteIP = resolvedIP ?? cleanHost
        let isIPv4 = Self.isIPv4Address(remoteIP)
        let cfg = ActiveOpenSshConfig(
            hostname: cleanHost,
            port: profile.port,
            username: cleanUser,
            keyPath: candidate.keyPath,
            secret: candidate.secret,
            strictHostKeyChecking: candidate.strictHostKeyChecking,
            forceIPv4: isIPv4,
            allowPubkeyAgent: candidate.allowPubkeyAgent,
            poolSize: max(1, min(4, profile.sshPoolSize)),
            proxyJump: profile.proxyJump.trimmingCharacters(in: .whitespacesAndNewlines),
            identityAgent: profile.identityAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        )

        do {
            let procs = try await launchOpenSshPool(config: cfg, attemptId: attemptId)
            guard connectionAttemptId == attemptId else {
                procs.forEach { $0.stop() }
                return
            }
            self.activeOpenSshConfig = cfg
            let pool = OpenSshPortPool(ports: procs.map(\.socksPort))
            self.openSshProcesses = procs
            self.openSshPool = pool
            appendLog("[ssh] OpenSSH direct pool ready (\(procs.count) multiplexed connections)")
            let transport = TunnelTransport.openSsh(pool: pool) { [weak self] line in
                Task { @MainActor in self?.appendLog(line) }
            }
            await finishTunnelBringUp(transport: transport, profile: profile, remoteIP: remoteIP, attemptId: attemptId)
        } catch {
            guard connectionAttemptId == attemptId else { return }
            appendLog("[ssh] Direct OpenSSH deferred to CSSH verification/auth: \(error.localizedDescription)")
            startLibsshSetup(profile: profile)
        }
    }

    private func startLibsshSetup(profile: VPNProfile) {
        let config = SshTargetConfig(
            hostname: profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines),
            port: profile.port,
            username: profile.username.trimmingCharacters(in: .whitespacesAndNewlines),
            authMode: profile.authMode,
            password: store.password(for: profile),
            privateKeyPath: profile.privateKeyPath,
            keyPassphrase: store.passphrase(for: profile)
        )
        sshSession = SocketSession(config: config, knownHostsPath: store.knownHostsPath, delegate: self)
    }

    private func resolveRemoteIP(hostname: String) async -> String? {
        if Self.isIPv4Address(hostname) || Self.isIPv6Address(hostname) {
            return hostname
        }
        return await withCheckedContinuation { cont in
            probeQueue.async {
                cont.resume(returning: SocketSession.resolveIPv4(hostname: hostname))
            }
        }
    }

    private static func isIPv4Address(_ value: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, value, &addr) == 1
    }

    private static func isIPv6Address(_ value: String) -> Bool {
        var addr = in6_addr()
        return inet_pton(AF_INET6, value, &addr) == 1
    }

    func disconnect() {
        appendLog("Disconnecting...")
        disconnectSync(nextState: .disconnected)
    }

    func disconnectSync(nextState: VPNState = .disconnected) {
        connectionAttemptId = UUID()
        isReconnecting = false
        reconnectTask?.cancel()
        reconnectTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        if let wakeObserver {
            NotificationCenter.default.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }

        systemProxyManager.restore()
        systemProxyActive = false

        tunnelHelper?.stop()
        tunnelHelper = nil

        httpProxyServer?.stop()
        httpProxyServer = nil
        activeHttpPort = nil

        socksServer?.stop()
        socksServer = nil

        for forwarder in portForwarders.values {
            forwarder.stop()
        }
        portForwarders.removeAll()
        activeForwardIds.removeAll()
        tunnelTestResult = nil
        isTestingTunnel = false

        for proc in openSshProcesses {
            proc.stop()
        }
        openSshProcesses.removeAll()
        openSshPool = nil
        activeOpenSshConfig = nil
        tunnelTransport = nil

        if let sess = sshSession {
            sshSession = nil
            sess.shutdown()
        }

        activeConnections = 0
        activeProfile = nil
        activeRemoteIP = nil
        activeUtunName = nil
        state = nextState
    }

    func resolveHostKeyPrompt(accepted: Bool) {
        guard let prompt = hostKeyPrompt else { return }
        hostKeyPrompt = nil
        prompt.continuation.resume(returning: accepted)
    }

    func resolveSecretPrompt(value: String?) {
        guard let prompt = secretPrompt else { return }
        secretPrompt = nil
        prompt.continuation.resume(returning: value)
    }

    // MARK: - VpnSessionDelegate

    nonisolated func verifyHostKey(hostname: String, port: Int, fingerprint: String, mismatch: Bool) async -> Bool {
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
        }
        return await withCheckedContinuation { cont in
            Task { @MainActor in
                self.hostKeyPrompt = HostKeyPrompt(
                    hostname: hostname,
                    port: port,
                    fingerprint: fingerprint,
                    mismatch: mismatch,
                    continuation: cont
                )
            }
        }
    }

    nonisolated func promptSecret(title: String, message: String) async -> String? {
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
        }
        return await withCheckedContinuation { cont in
            Task { @MainActor in
                self.secretPrompt = SecretPrompt(title: title, message: message, continuation: cont)
            }
        }
    }

    nonisolated func sessionConnected(session: SocketSession, remoteIP: String) async {
        await MainActor.run {
            guard self.sshSession === session, let profile = self.activeProfile else { return }
            let attemptId = self.connectionAttemptId
            Task { @MainActor in
                await self.startProxyAndTunnel(session: session, profile: profile, remoteIP: remoteIP, attemptId: attemptId)
            }
        }
    }

    nonisolated func sessionDisconnected(session: SocketSession, reason: String) async {
        await MainActor.run {
            guard self.sshSession === session else { return }
            self.appendLog("SSH disconnected: \(reason)")
            self.disconnectSync(nextState: .error(reason))
        }
    }

    nonisolated func sessionLog(_ message: String) {
        Task { @MainActor in
            self.appendLog(message)
        }
    }

    // MARK: - Proxy + utun bring-up

    private func launchSingleOpenSshWorker(
        config: ActiveOpenSshConfig,
        knownHosts: [String],
        isPrimary: Bool,
        attemptId: UUID
    ) async throws -> OpenSshTunnelProcess {
        let proc = try OpenSshTunnelProcess()
        proc.onLog = { [weak self] line in
            if isPrimary || line.localizedCaseInsensitiveContains("error") || line.localizedCaseInsensitiveContains("failed") {
                Task { @MainActor in self?.appendLog(line) }
            }
        }
        proc.onUnexpectedExit = { [weak self, weak proc] code in
            Task { @MainActor in
                guard let self, let proc else { return }
                self.handleUnexpectedWorkerExit(proc: proc, code: code, attemptId: attemptId)
            }
        }
        try await proc.start(
            hostname: config.hostname,
            port: config.port,
            username: config.username,
            keyPath: config.keyPath,
            secret: config.secret,
            knownHostsFiles: knownHosts,
            strictHostKeyChecking: config.strictHostKeyChecking,
            forceIPv4: config.forceIPv4,
            enableControlMaster: isPrimary,
            allowPubkeyAgent: config.allowPubkeyAgent,
            proxyJump: config.proxyJump,
            identityAgent: config.identityAgent
        )
        return proc
    }

    private func launchOpenSshPool(
        config: ActiveOpenSshConfig,
        attemptId: UUID
    ) async throws -> [OpenSshTunnelProcess] {
        let knownHosts = [store.knownHostsPath, SshKeyDiscovery.userKnownHostsPath]
        let poolCount = max(1, min(4, config.poolSize))

        var started: [OpenSshTunnelProcess] = []
        var lastError: Error?

        await withTaskGroup(of: Result<OpenSshTunnelProcess, Error>.self) { group in
            for idx in 0..<poolCount {
                group.addTask {
                    do {
                        let proc = try await self.launchSingleOpenSshWorker(
                            config: config,
                            knownHosts: knownHosts,
                            isPrimary: idx == 0,
                            attemptId: attemptId
                        )
                        return .success(proc)
                    } catch {
                        return .failure(error)
                    }
                }
            }

            for await result in group {
                switch result {
                case .success(let proc):
                    started.append(proc)
                case .failure(let error):
                    lastError = error
                }
            }
        }

        guard self.connectionAttemptId == attemptId else {
            started.forEach { $0.stop() }
            throw CancellationError()
        }

        guard !started.isEmpty else {
            throw lastError ?? NSError(domain: "VPNManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "No OpenSSH tunnel worker started"])
        }
        return started
    }

    private func handleUnexpectedWorkerExit(proc: OpenSshTunnelProcess, code: Int32, attemptId: UUID) {
        guard connectionAttemptId == attemptId, state.isConnected || isReconnecting else { return }
        openSshProcesses.removeAll { $0 === proc }
        openSshPool?.remove(port: proc.socksPort)
        let remaining = openSshPool?.count ?? 0

        if remaining > 0 {
            appendLog("[ssh] worker :\(proc.socksPort) exited (code \(code)); \(remaining) active — respawning replacement")
            if let cfg = activeOpenSshConfig {
                respawnWorker(config: cfg, attemptId: attemptId)
            }
            return
        }

        guard activeProfile?.autoReconnect == true, let cfg = activeOpenSshConfig else {
            appendLog("OpenSSH tunnel pool exited unexpectedly (code \(code))")
            disconnectSync(nextState: .error("OpenSSH exited (\(code))"))
            return
        }

        appendLog("[ssh] all tunnel workers exited (code \(code)); auto-reconnecting (keeping utun active)...")
        startReconnectLoop(config: cfg, attemptId: attemptId)
    }

    private func respawnWorker(config: ActiveOpenSshConfig, attemptId: UUID) {
        let knownHosts = [store.knownHostsPath, SshKeyDiscovery.userKnownHostsPath]
        let needsControlMaster = openSshProcesses.allSatisfy { $0.controlSocketPath == nil }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard self.connectionAttemptId == attemptId, (self.state.isConnected || self.isReconnecting) else { return }
            guard (self.openSshPool?.count ?? 0) < config.poolSize else { return }
            do {
                let proc = try await self.launchSingleOpenSshWorker(
                    config: config,
                    knownHosts: knownHosts,
                    isPrimary: needsControlMaster,
                    attemptId: attemptId
                )
                guard self.connectionAttemptId == attemptId, (self.state.isConnected || self.isReconnecting) else {
                    proc.stop()
                    return
                }
                self.openSshProcesses.append(proc)
                self.openSshPool?.add(port: proc.socksPort)
                self.appendLog("[ssh] replacement worker ready on :\(proc.socksPort) (\(self.openSshPool?.count ?? 0) active)")
            } catch {
                guard self.connectionAttemptId == attemptId else { return }
                self.appendLog("[ssh] worker respawn failed: \(error.localizedDescription)")
            }
        }
    }

    private func startReconnectLoop(config: ActiveOpenSshConfig, attemptId: UUID) {
        guard !isReconnecting else { return }
        isReconnecting = true
        if activeProfile?.killSwitch == true {
            socksServer?.setKillSwitchBlocking(true)
            httpProxyServer?.setKillSwitchBlocking(true)
            appendLog("[VPN] Kill switch engaged while reconnecting SSH")
        }
        state = .reconnecting("SSH tunnel lost, retrying...")

        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor in
            let delays: [UInt64] = [1, 2, 4, 8, 12]
            var retryIdx = 0
            while !Task.isCancelled && self.connectionAttemptId == attemptId && self.isReconnecting {
                let waitSec = delays[min(retryIdx, delays.count - 1)]
                retryIdx += 1
                self.state = .reconnecting("Attempt #\(retryIdx) in \(waitSec)s...")
                try? await Task.sleep(nanoseconds: waitSec * 1_000_000_000)
                guard !Task.isCancelled, self.connectionAttemptId == attemptId, self.isReconnecting else { return }

                self.state = .reconnecting("Connecting SSH workers (attempt #\(retryIdx))...")
                do {
                    let procs = try await self.launchOpenSshPool(config: config, attemptId: attemptId)
                    guard !Task.isCancelled, self.connectionAttemptId == attemptId else {
                        procs.forEach { $0.stop() }
                        return
                    }
                    self.openSshProcesses = procs
                    self.openSshPool?.replaceAll(ports: procs.map(\.socksPort))
                    self.socksServer?.setKillSwitchBlocking(false)
                    self.httpProxyServer?.setKillSwitchBlocking(false)
                    self.isReconnecting = false
                    let socksPort = Int(self.socksServer?.port ?? UInt16(self.activeProfile?.socksPort ?? 1088))
                    let remoteIP = self.activeRemoteIP ?? config.hostname
                    self.state = .connected(utunName: self.activeUtunName, remoteIP: remoteIP, socksPort: socksPort)
                    self.appendLog("[ssh] Auto-reconnected OpenSSH pool (\(procs.count) workers)")
                    return
                } catch {
                    self.appendLog("[ssh] Reconnect attempt #\(retryIdx) failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func startProxyAndTunnel(session: SocketSession, profile: VPNProfile, remoteIP: String, attemptId: UUID) async {
        // Prefer /usr/bin/ssh -D pool for pipelined multi-channel direct-tcpip multiplexing;
        // keep CSSH as automatic fallback if OpenSSH cannot run (e.g. interactive challenge auth).
        var transport: TunnelTransport?
        let canLaunchOpenSsh = FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh")
            && (session.authenticatedKeyPath != nil || !(session.authenticatedSecret ?? "").isEmpty)

        if canLaunchOpenSsh {
            state = .connecting("Starting OpenSSH tunnel pool...")
            let cfg = ActiveOpenSshConfig(
                hostname: profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines),
                port: profile.port,
                username: profile.username.trimmingCharacters(in: .whitespacesAndNewlines),
                keyPath: session.authenticatedKeyPath,
                secret: session.authenticatedSecret,
                strictHostKeyChecking: false,
                forceIPv4: Self.isIPv4Address(remoteIP),
                allowPubkeyAgent: false,
                poolSize: max(1, min(4, profile.sshPoolSize)),
                proxyJump: profile.proxyJump.trimmingCharacters(in: .whitespacesAndNewlines),
                identityAgent: profile.identityAgent.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            do {
                let procs = try await launchOpenSshPool(config: cfg, attemptId: attemptId)
                guard self.connectionAttemptId == attemptId else {
                    procs.forEach { $0.stop() }
                    return
                }
                // Shut down the temporary CSSH setup session once OpenSSH -D pool is live.
                if self.sshSession === session {
                    self.sshSession = nil
                    session.shutdown()
                }
                self.activeOpenSshConfig = cfg
                let pool = OpenSshPortPool(ports: procs.map(\.socksPort))
                self.openSshProcesses = procs
                self.openSshPool = pool
                appendLog("[ssh] OpenSSH pool ready (\(procs.count) multiplexed connections)")
                transport = .openSsh(pool: pool) { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            } catch {
                guard self.connectionAttemptId == attemptId else { return }
                for proc in self.openSshProcesses { proc.stop() }
                self.openSshProcesses.removeAll()
                self.openSshPool = nil
                appendLog("[ssh] OpenSSH fallback to CSSH: \(error.localizedDescription)")
            }
        }

        guard self.connectionAttemptId == attemptId else { return }
        let chosenTransport = transport ?? .libssh2(session)
        await finishTunnelBringUp(transport: chosenTransport, profile: profile, remoteIP: remoteIP, attemptId: attemptId)
    }

    private func finishTunnelBringUp(transport chosenTransport: TunnelTransport, profile: VPNProfile, remoteIP: String, attemptId: UUID) async {
        let port = UInt16(clamping: max(1024, min(65535, profile.socksPort)))
        self.tunnelTransport = chosenTransport
        self.activeRemoteIP = remoteIP

        let server = Socks5Server(port: port, transport: chosenTransport) { [weak self] conns, tx, rx in
            Task { @MainActor in
                guard let self else { return }
                self.activeConnections = conns
                self.bytesSent = tx
                self.bytesReceived = rx
            }
        }

        do {
            try server.start()
            self.socksServer = server
        } catch {
            appendLog("Failed to start SOCKS5 proxy: \(error.localizedDescription)")
            disconnectSync(nextState: .error(error.localizedDescription))
            return
        }

        let desiredHttpPort = UInt16(clamping: max(1024, min(65535, profile.httpProxyPort)))
        let resolvedHttpPort = desiredHttpPort == port ? UInt16(port == 65535 ? 65534 : port + 1) : desiredHttpPort
        let httpServer = HttpProxyServer(
            port: resolvedHttpPort,
            socksPort: port,
            transport: chosenTransport,
            pacBypassLAN: profile.bypassLAN,
            pacBypassCIDRs: profile.customBypassCIDRs,
            onTraffic: { [weak server] sent, received in
                server?.addTraffic(sent: sent, received: received)
            }
        )
        do {
            try httpServer.start()
            self.httpProxyServer = httpServer
            self.activeHttpPort = Int(resolvedHttpPort)
            appendLog("[HTTP] Proxy + PAC ready on 127.0.0.1:\(resolvedHttpPort) (/proxy.pac)")
        } catch {
            appendLog("[HTTP] Proxy disabled: \(error.localizedDescription)")
        }

        syncPortForwards(profile.portForwards)

        switch profile.proxyMode {
        case .localOnly:
            self.activeUtunName = nil
            state = .connected(utunName: nil, remoteIP: remoteIP, socksPort: Int(port))
            startConnectivityObservers(attemptId: attemptId)
            return

        case .systemProxy:
            self.activeUtunName = nil
            do {
                try systemProxyManager.enable(
                    socksPort: port,
                    httpPort: resolvedHttpPort,
                    bypassLAN: profile.bypassLAN,
                    customBypassCIDRs: profile.customBypassCIDRs
                )
                self.systemProxyActive = true
                appendLog("[System Proxy] Configured macOS proxies on \(systemProxyManager.appliedServicesDescription)")
                state = .connected(utunName: nil, remoteIP: remoteIP, socksPort: Int(port))
                startConnectivityObservers(attemptId: attemptId)
            } catch {
                appendLog("Failed to configure System Proxy: \(error.localizedDescription)")
                disconnectSync(nextState: .error(error.localizedDescription))
            }
            return

        case .fullVPN:
            break
        }

        state = .connecting(helperStatus.isReady ? "Starting macOS utun VPN..." : "Installing Privileged Helper (one-time prompt)...")
        let helper = TunnelHelperClient()
        helper.onLog = { [weak self] line in
            Task { @MainActor in
                self?.appendLog(line)
            }
        }
        helper.onUnexpectedStop = { [weak self] status in
            Task { @MainActor in
                guard let self, self.connectionAttemptId == attemptId, (self.state.isConnected || self.isReconnecting) else { return }
                self.appendLog("Tunnel helper stopped unexpectedly: \(status)")
                self.disconnectSync(nextState: .error("Tunnel stopped (\(status))"))
            }
        }
        self.tunnelHelper = helper

        let bypassCidrs = SplitTunnelCIDR.effectiveBypassCIDRs(
            bypassLAN: profile.bypassLAN,
            bypassChinaIPs: profile.bypassChinaIPs,
            customBypassCIDRs: profile.customBypassCIDRs
        )
        let proxyCidrs = profile.customProxyCIDRs.compactMap(SplitTunnelCIDR.normalize)

        Task {
            let ipv6Supported = await self.probeIPv6Support(socksPort: port)
            guard self.connectionAttemptId == attemptId else { return }
            if !ipv6Supported {
                self.appendLog("[VPN] VPS IPv6 unreachable; disabling IPv6 TCP listener on utun for instant IPv4 fallback")
            }
            do {
                let utunName = try await helper.start(
                    socksPort: port,
                    vpsIP: remoteIP,
                    ipv6TcpEnabled: ipv6Supported,
                    bypassCidrs: bypassCidrs,
                    proxyCidrs: proxyCidrs
                )
                guard self.connectionAttemptId == attemptId else {
                    helper.stop()
                    return
                }
                self.refreshHelperStatus()
                self.activeUtunName = utunName
                self.appendLog("System-wide VPN active on \(utunName) (bypassing \(remoteIP))")
                self.state = .connected(utunName: utunName, remoteIP: remoteIP, socksPort: Int(port))
                self.startConnectivityObservers(attemptId: attemptId)
            } catch {
                guard self.connectionAttemptId == attemptId else { return }
                self.refreshHelperStatus()
                self.appendLog("Failed to start utun VPN: \(error.localizedDescription)")
                self.disconnectSync(nextState: .error(error.localizedDescription))
            }
        }
    }

    private func startConnectivityObservers(attemptId: UUID) {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        lastPathSummary = ""
        monitor.pathUpdateHandler = { [weak self] path in
            let ifaces = path.availableInterfaces
                .filter { !$0.name.hasPrefix("utun") }
                .map(\.name)
                .sorted()
                .joined(separator: ",")
            let summary = "\(path.status == .satisfied ? "up" : "down"):\(ifaces)"
            Task { @MainActor [weak self] in
                guard let self, self.connectionAttemptId == attemptId else { return }
                if self.lastPathSummary.isEmpty {
                    self.lastPathSummary = summary
                    return
                }
                guard summary != self.lastPathSummary else { return }
                self.lastPathSummary = summary
                self.appendLog("[Network] Path changed (\(summary))")
                if path.status == .satisfied,
                   self.activeProfile?.autoReconnect == true,
                   let cfg = self.activeOpenSshConfig,
                   (self.openSshPool?.count ?? 0) == 0,
                   !self.isReconnecting {
                    self.startReconnectLoop(config: cfg, attemptId: attemptId)
                }
            }
        }
        monitor.start(queue: probeQueue)
        self.pathMonitor = monitor

        if let wakeObserver {
            NotificationCenter.default.removeObserver(wakeObserver)
        }
        self.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.connectionAttemptId == attemptId else { return }
                self.appendLog("[System] Woke from sleep; verifying SSH tunnel")
                if self.activeProfile?.autoReconnect == true,
                   let cfg = self.activeOpenSshConfig,
                   (self.openSshPool?.count ?? 0) == 0,
                   !self.isReconnecting {
                    self.startReconnectLoop(config: cfg, attemptId: attemptId)
                }
            }
        }
    }

    private func probeIPv6Support(socksPort: UInt16) async -> Bool {
        do {
            let (conn, _) = try await Socks5Dialer.openStream(
                to: "2606:4700:4700::1111",
                port: 443,
                viaSocksPort: socksPort,
                queue: probeQueue,
                timeoutSeconds: 1.5
            )
            conn.cancel()
            return true
        } catch {
            return false
        }
    }

    func syncPortForwards(_ rules: [PortForwardRule]) {
        guard let transport = tunnelTransport else {
            for fw in portForwarders.values { fw.stop() }
            portForwarders.removeAll()
            activeForwardIds.removeAll()
            return
        }

        let ruleMap = Dictionary(uniqueKeysWithValues: rules.filter(\.enabled).map { ($0.id, $0) })

        for (id, existing) in portForwarders {
            if let updated = ruleMap[id],
               updated.localPort == existing.rule.localPort,
               updated.remoteHost == existing.rule.remoteHost,
               updated.remotePort == existing.rule.remotePort {
                continue
            }
            existing.stop()
            portForwarders.removeValue(forKey: id)
            activeForwardIds.remove(id)
        }

        for rule in rules where rule.enabled && portForwarders[rule.id] == nil {
            let fw = LocalPortForwarder(rule: rule, transport: transport) { [weak self] tx, rx in
                Task { @MainActor in
                    self?.bytesSent += tx
                    self?.bytesReceived += rx
                }
            }
            do {
                try fw.start()
                portForwarders[rule.id] = fw
                activeForwardIds.insert(rule.id)
            } catch {
                appendLog("[PF -L :\(rule.localPort)] failed to start: \(error.localizedDescription)")
            }
        }
    }

    /// Tests end-to-end forwarding through the active local SOCKS5 proxy (`127.0.0.1:<socksPort>`)
    /// so `Verify Tunnel` validates the exact same multiplexed tunnel used by browsers & `utun`.
    func runTunnelSelfTest() {
        guard let server = socksServer, !isTestingTunnel else { return }
        let socksPort = server.port
        isTestingTunnel = true
        tunnelTestResult = "Testing SOCKS5 :\(socksPort) -> api.ipify.org:80..."
        appendLog("[Verify] Probing SOCKS5 127.0.0.1:\(socksPort) -> api.ipify.org:80")

        let start = Date()
        Task {
            let result = await performSocksHttpProbe(socksPort: socksPort)
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
            self.isTestingTunnel = false
            switch result {
            case .success(let body):
                let msg = "Tunnel OK (\(elapsedMs)ms) -> Egress IP: \(body)"
                self.tunnelTestResult = msg
                self.appendLog("[Verify] \(msg)")
            case .failure(let error):
                let msg = "Tunnel FAILED (\(elapsedMs)ms): \(error.localizedDescription)"
                self.tunnelTestResult = msg
                self.appendLog("[Verify] \(msg)")
            }
        }
    }

    private func performSocksHttpProbe(socksPort: UInt16) async -> Result<String, NSError> {
        do {
            let (conn, leftover) = try await Socks5Dialer.openStream(
                to: "api.ipify.org",
                port: 80,
                viaSocksPort: socksPort,
                queue: probeQueue,
                timeoutSeconds: 8.0
            )
            defer { conn.cancel() }

            final class RxState: @unchecked Sendable {
                let lock = NSLock()
                var data = Data()
                var done = false
            }

            let rxState = RxState()
            if !leftover.isEmpty {
                rxState.data.append(leftover)
            }

            return await withCheckedContinuation { cont in
                let finish: (Result<String, NSError>) -> Void = { res in
                    let shouldResume = rxState.lock.withLock { () -> Bool in
                        if rxState.done { return false }
                        rxState.done = true
                        return true
                    }
                    if shouldResume {
                        cont.resume(returning: res)
                    }
                }

                probeQueue.asyncAfter(deadline: .now() + 8.0) {
                    finish(.failure(NSError(domain: "Verify", code: -1, userInfo: [NSLocalizedDescriptionKey: "HTTP read timed out after 8s"])))
                }

                func receiveLoop() {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, error in
                        if let data, !data.isEmpty {
                            rxState.lock.withLock { rxState.data.append(data) }
                        }
                        if isComplete || error != nil {
                            let raw = rxState.lock.withLock { rxState.data }
                            let text = String(data: raw, encoding: .utf8) ?? ""
                            let body = text.components(separatedBy: "\r\n\r\n").last?
                                .trimmingCharacters(in: .whitespacesAndNewlines) ?? text
                            if !body.isEmpty {
                                finish(.success(body))
                            } else {
                                finish(.failure(NSError(domain: "Verify", code: -2, userInfo: [NSLocalizedDescriptionKey: error?.localizedDescription ?? "Empty HTTP response"])))
                            }
                            return
                        }
                        receiveLoop()
                    }
                }

                let req = Data("GET / HTTP/1.1\r\nHost: api.ipify.org\r\nConnection: close\r\n\r\n".utf8)
                conn.send(content: req, completion: .contentProcessed { err in
                    if let err {
                        finish(.failure(err as NSError))
                        return
                    }
                    receiveLoop()
                })
            }
        } catch {
            return .failure(error as NSError)
        }
    }

    /// Builds launch arguments for an interactive `/usr/bin/ssh` terminal session.
    /// When an OpenSSH tunnel with an active ControlMaster socket matches the profile,
    /// the shell channel multiplexes directly over the already-authenticated SSH connection.
    func makeSshTerminalLaunchSpec(for profile: VPNProfile) -> SshTerminalLaunchSpec? {
        let cleanHost = profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanUser.isEmpty else { return nil }

        let target = "\(cleanUser)@\(cleanHost)"
        let displayTarget = "\(target):\(profile.port)"
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        if env["LANG"] == nil {
            env["LANG"] = "en_US.UTF-8"
        }

        var previewParts = ["ssh"]
        if profile.port != 22 {
            previewParts += ["-p", "\(profile.port)"]
        }
        let resolvedKeyPath: String? = {
            guard profile.authMode == .sshKey else { return nil }
            if !profile.privateKeyPath.isEmpty { return profile.privateKeyPath }
            return SshKeyDiscovery.discoverPrivateKeys().first
        }()
        if let resolvedKeyPath, !resolvedKeyPath.isEmpty {
            previewParts += ["-i", shellQuote(resolvedKeyPath)]
        }
        previewParts.append(target)
        let shellCommandPreview = previewParts.joined(separator: " ")

        let sockPath: String? = (state.isConnected && activeProfile?.id == profile.id)
            ? openSshProcesses.compactMap(\.controlSocketPath).first(where: { FileManager.default.fileExists(atPath: $0) })
            : nil

        if let sockPath {
            let args = [
                "-S", sockPath,
                "-p", "\(profile.port)",
                "-t",
                target
            ]
            return SshTerminalLaunchSpec(
                profileId: profile.id,
                displayTarget: displayTarget,
                executable: "/usr/bin/ssh",
                args: args,
                environment: env.map { "\($0.key)=\($0.value)" },
                shellCommandPreview: shellCommandPreview,
                isMultiplexed: true,
                askpassDir: nil
            )
        }

        var args = [
            "-t",
            "-p", "\(profile.port)",
            "-o", "ControlMaster=no",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "TCPKeepAlive=yes",
            "-o", "StrictHostKeyChecking=accept-new"
        ]
        let cleanJump = profile.proxyJump.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanJump.isEmpty {
            args += ["-J", cleanJump]
        }
        let cleanAgent = SshConfigParser.expandPath(profile.identityAgent.trimmingCharacters(in: .whitespacesAndNewlines))
        if !cleanAgent.isEmpty {
            args += ["-o", "IdentityAgent=\(cleanAgent)"]
            if cleanAgent != "none" && env["SSH_AUTH_SOCK"] == nil {
                env["SSH_AUTH_SOCK"] = cleanAgent
            }
        } else if env["SSH_AUTH_SOCK"] == nil, let detected = SshKeyDiscovery.detectedAgentSocket() {
            args += ["-o", "IdentityAgent=\(detected)"]
            env["SSH_AUTH_SOCK"] = detected
        }
        if let remoteIP = activeRemoteIP, Self.isIPv4Address(remoteIP) {
            args.insert("-4", at: 0)
        }

        let knownHosts = [store.knownHostsPath, SshKeyDiscovery.userKnownHostsPath].filter { !$0.isEmpty }
        if !knownHosts.isEmpty {
            let quoted = knownHosts.map { "\"\($0)\"" }.joined(separator: " ")
            args += ["-o", "UserKnownHostsFile=\(quoted)"]
        }

        var secret: String?
        if let keyPath = resolvedKeyPath, !keyPath.isEmpty, FileManager.default.fileExists(atPath: keyPath) {
            args += ["-i", keyPath, "-o", "IdentitiesOnly=yes", "-o", "PubkeyAuthentication=yes"]
            let passphrase = store.passphrase(for: profile)
            if !passphrase.isEmpty {
                secret = passphrase
            }
        } else {
            let pw = store.password(for: profile)
            if !pw.isEmpty {
                secret = pw
            }
        }

        var askpassDir: URL?
        if let secret, !secret.isEmpty {
            askpassDir = try? OpenSshTunnelProcess.createAskpassEnv(secret: secret, env: &env)
        }
        args.append(target)

        return SshTerminalLaunchSpec(
            profileId: profile.id,
            displayTarget: displayTarget,
            executable: "/usr/bin/ssh",
            args: args,
            environment: env.map { "\($0.key)=\($0.value)" },
            shellCommandPreview: shellCommandPreview,
            isMultiplexed: false,
            askpassDir: askpassDir
        )
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func appendLog(_ text: String) {
        let timestamp = Self.logTimeFormatter.string(from: Date())
        logs.append("[\(timestamp)] \(text)")
        if logs.count > 300 {
            logs.removeFirst(logs.count - 300)
        }
    }
}
