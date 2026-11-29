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

    /// Converts interactive terminal args (options..., destination) into a non-interactive
    /// batch invocation. SSH options must precede the destination; anything after it is
    /// sent to the remote shell as the command.
    static func batchArgs(fromInteractive args: [String], remoteCommand: String) -> [String] {
        var options = args.filter { $0 != "-t" }
        guard let destination = options.popLast() else { return [] }
        return options + ["-T", "-o", "BatchMode=yes", destination, remoteCommand]
    }
}

struct NetworkPathSnapshot: Equatable {
    let isUp: Bool
    let interfaces: Set<String>

    /// Virtual, peer-to-peer, and link-local interfaces (AirDrop/Handoff `awdl`, `llw`, `nan`,
    /// `anpi`, bridges, and other tunnels) come and go during normal macOS operation without
    /// altering the physical uplink carrying SSH tunnels.
    private static let nonUplinkPrefixes = [
        "utun", "awdl", "llw", "ap", "nan", "anpi", "bridge", "lo", "gif", "stf", "p2p", "ipsec", "ppp"
    ]

    static func isUplinkInterface(_ name: String) -> Bool {
        !nonUplinkPrefixes.contains { name.hasPrefix($0) }
    }

    static func uplinkInterfaces(from names: [String]) -> Set<String> {
        Set(names.filter(isUplinkInterface))
    }

    var summary: String {
        "\(isUp ? "up" : "down"):\(interfaces.sorted().joined(separator: ","))"
    }

    /// Whether live workers may be stranded: the network came back after being down (or having no
    /// physical uplink while a utun held `isUp == true`), or an interface that was present
    /// disappeared while at least one uplink remains. Returns false when no physical uplink exists yet,
    /// so we wait for a usable interface rather than launching a doomed refresh into `up:`.
    static func requiresWorkerRefresh(from previous: NetworkPathSnapshot, to current: NetworkPathSnapshot) -> Bool {
        guard current.isUp, !current.interfaces.isEmpty else { return false }
        if !previous.isUp || previous.interfaces.isEmpty { return true }
        return !previous.interfaces.isSubset(of: current.interfaces)
    }
}

/// One-shot holder for the outcome of a libssh2 session created during reconnect.
///
/// `SocketSession` reports its result through `VpnSessionDelegate` rather than by returning, so
/// the reconnect loop parks on this while the delegate callbacks race to finish it. Only ever
/// touched from the main actor.
@MainActor
final class LibsshConnectAwaiter {
    private var continuation: CheckedContinuation<String?, Never>?
    private var finished = false

    func park(_ continuation: CheckedContinuation<String?, Never>) {
        guard !finished else {
            continuation.resume(returning: nil)
            return
        }
        self.continuation = continuation
    }

    /// Resumes the waiting loop with the remote IP on success, or nil on failure or timeout.
    /// Safe to call more than once; later calls are ignored.
    func finish(remoteIP: String?) {
        guard !finished else { return }
        finished = true
        let cont = continuation
        continuation = nil
        cont?.resume(returning: remoteIP)
    }
}

struct ThroughputSample: Identifiable {
    let id = UUID()
    let timestamp: Date
    let txBytesPerSec: Double
    let rxBytesPerSec: Double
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
    @Published var throughputSamples: [ThroughputSample] = []
    @Published var currentTxRateBps: Double = 0
    @Published var currentRxRateBps: Double = 0
    @Published var bbrStatus: String?
    @Published var isCheckingBBR = false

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
    /// Target used to rebuild the libssh2/CSSH session when it is the live transport.
    private var activeLibsshConfig: SshTargetConfig?
    /// Session created by a CSSH reconnect attempt, awaiting its connect outcome.
    private var libsshReconnectSession: SocketSession?
    private var libsshReconnectAwaiter: LibsshConnectAwaiter?
    /// Byte totals carried across a listener rebind, so the UI does not appear to reset.
    private var trafficBaseTx: UInt64 = 0
    private var trafficBaseRx: UInt64 = 0
    private var isReconnecting = false
    private var reconnectTask: Task<Void, Never>?
    /// Replacement workers currently being launched for `connectionAttemptId` outside the full reconnect loop.
    private var respawnsInFlight = 0
    private var throughputTimer: Timer?
    private var lastSampledTx: UInt64 = 0
    private var lastSampledRx: UInt64 = 0
    private var pathMonitor: NWPathMonitor?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var sleptAt: Date?
    private var lastPathSnapshot: NetworkPathSnapshot?
    /// True while a fresh worker pool is starting alongside the existing one after a network change.
    private var isRefreshingPool = false
    /// Monotonically incremented whenever the entire worker pool is replaced or torn down so late
    /// respawned workers from a previous pool cannot be added after a swap.
    private var poolEpoch: UInt64 = 0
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
        let hostKeyChecking: HostKeyChecking
        /// Read the host key and get the user's approval before OpenSSH connects.
        let needsHostKeyApproval: Bool
    }

    /// Credentials usable for a direct OpenSSH connection, plus whether the libssh2/CSSH
    /// fallback could authenticate with the same inputs (it cannot use agent or FIDO keys).
    private struct DirectCredentials {
        let keyPath: String?
        let secret: String?
        let allowPubkeyAgent: Bool
        let fallbackCanAuthenticate: Bool
    }

    private struct ActiveOpenSshConfig {
        let hostname: String
        let port: Int
        let username: String
        let keyPath: String?
        let secret: String?
        let hostKeyChecking: HostKeyChecking
        let forceIPv4: Bool
        let allowPubkeyAgent: Bool
        let poolSize: Int
        let proxyJump: String
        let identityAgent: String
    }

    /// Resolves which credentials a direct OpenSSH connection would use, independent of host-key
    /// trust. Returns nil when no credential can authenticate non-interactively.
    private func directCredentials(for profile: VPNProfile, hasJump: Bool, hasAgent: Bool) -> DirectCredentials? {
        switch profile.authMode {
        case .password:
            let pw = store.password(for: profile)
            guard !pw.isEmpty else { return nil }
            return DirectCredentials(keyPath: nil, secret: pw, allowPubkeyAgent: false, fallbackCanAuthenticate: true)

        case .sshKey:
            let passphrase = store.passphrase(for: profile)

            if !profile.privateKeyPath.isEmpty {
                let keyPath = SshConfigParser.expandPath(profile.privateKeyPath)
                guard FileManager.default.fileExists(atPath: keyPath) else {
                    // Configured key is gone; an agent or the jump host may still carry the auth.
                    guard hasAgent || hasJump else { return nil }
                    return DirectCredentials(keyPath: nil, secret: nil, allowPubkeyAgent: true, fallbackCanAuthenticate: false)
                }
                let isSk = SshKeyDiscovery.isSecurityKeyFile(path: keyPath)
                let needsPassphrase = SshKeyDiscovery.keyFileRequiresPassphrase(path: keyPath)
                let agentAvailable = hasAgent || SshKeyDiscovery.detectedAgentSocket() != nil
                // A locked key with neither a stored passphrase nor an agent cannot be used here.
                if !isSk && !hasJump && passphrase.isEmpty && needsPassphrase && !agentAvailable {
                    return nil
                }
                return DirectCredentials(
                    keyPath: keyPath,
                    secret: passphrase.isEmpty ? nil : passphrase,
                    allowPubkeyAgent: hasAgent,
                    fallbackCanAuthenticate: !isSk && (!needsPassphrase || !passphrase.isEmpty)
                )
            }

            if hasAgent || SshKeyDiscovery.detectedAgentSocket() != nil {
                return DirectCredentials(keyPath: nil, secret: nil, allowPubkeyAgent: true, fallbackCanAuthenticate: false)
            }

            if let first = SshKeyDiscovery.discoverPrivateKeys().first {
                guard FileManager.default.fileExists(atPath: first) else { return nil }
                let isSk = SshKeyDiscovery.isSecurityKeyFile(path: first)
                let needsPassphrase = SshKeyDiscovery.keyFileRequiresPassphrase(path: first)
                if !isSk && !hasJump && passphrase.isEmpty && needsPassphrase {
                    return nil
                }
                return DirectCredentials(
                    keyPath: first,
                    secret: passphrase.isEmpty ? nil : passphrase,
                    allowPubkeyAgent: false,
                    fallbackCanAuthenticate: !isSk && (!needsPassphrase || !passphrase.isEmpty)
                )
            }

            if hasJump {
                return DirectCredentials(keyPath: nil, secret: nil, allowPubkeyAgent: true, fallbackCanAuthenticate: false)
            }
            return nil
        }
    }

    private func directOpenSshCandidate(for profile: VPNProfile) -> DirectOpenSshCandidate? {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh") else { return nil }
        let hasJump = !profile.proxyJump.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAgent = !profile.identityAgent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        guard let creds = directCredentials(for: profile, hasJump: hasJump, hasAgent: hasAgent) else { return nil }

        let isKnown = SshKeyDiscovery.isHostKnown(
            hostname: profile.hostname,
            port: profile.port,
            knownHostsFiles: [store.knownHostsPath, SshKeyDiscovery.userKnownHostsPath]
        )

        // One trust decision for every authentication path, so agent and FIDO profiles no longer
        // record an unknown host key without showing the user its fingerprint.
        switch HostKeyPolicy.decide(
            isTargetKnown: isKnown,
            hasProxyJump: hasJump,
            fallbackCanAuthenticate: creds.fallbackCanAuthenticate,
            alreadyVerifiedThisSession: false
        ) {
        case .deferToFallbackPrompt:
            return nil

        case .start(let checking):
            if checking == .acceptNew {
                appendLog("[ssh] WARNING: \(profile.hostname) is not in known_hosts and its key cannot be read through the jump host; OpenSSH will record it on first use")
            }
            return DirectOpenSshCandidate(
                keyPath: creds.keyPath,
                secret: creds.secret,
                allowPubkeyAgent: creds.allowPubkeyAgent,
                hostKeyChecking: checking,
                needsHostKeyApproval: false
            )

        case .scanAndApprove:
            return DirectOpenSshCandidate(
                keyPath: creds.keyPath,
                secret: creds.secret,
                allowPubkeyAgent: creds.allowPubkeyAgent,
                hostKeyChecking: .strict,
                needsHostKeyApproval: true
            )
        }
    }

    /// Reads the target's host key with `ssh-keyscan` and asks the user to approve its fingerprint
    /// before OpenSSH connects. Returns the checking mode to use, or nil if the user declined.
    private func approveScannedHostKey(hostname: String, port: Int) async -> HostKeyChecking? {
        guard let scanned = await HostKeyScanner.scan(hostname: hostname, port: port) else {
            appendLog("[ssh] WARNING: could not read the host key for \(hostname):\(port) with ssh-keyscan; OpenSSH will record it on first use")
            return .acceptNew
        }

        appendLog("[ssh] \(hostname):\(port) offered \(scanned.keyType) key \(scanned.fingerprint)")
        let approved = await verifyHostKey(
            hostname: hostname,
            port: port,
            fingerprint: scanned.fingerprint,
            mismatch: false
        )
        guard approved else {
            appendLog("[ssh] Host key for \(hostname):\(port) was rejected")
            return nil
        }

        do {
            try HostKeyScanner.persist(knownHostsLine: scanned.knownHostsLine, to: store.knownHostsPath)
            appendLog("[ssh] Host key approved and saved to \(store.knownHostsPath)")
            return .strict
        } catch {
            appendLog("[ssh] Host key approved but could not be saved (\(error.localizedDescription)); trusting it for this session only")
            return .acceptNew
        }
    }

    private func connectDirectOpenSsh(profile: VPNProfile, candidate: DirectOpenSshCandidate, attemptId: UUID) async {
        let cleanHost = profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)

        var hostKeyChecking = candidate.hostKeyChecking
        if candidate.needsHostKeyApproval {
            state = .connecting("Verifying host key for \(cleanHost)...")
            guard let approved = await approveScannedHostKey(hostname: cleanHost, port: profile.port) else {
                guard connectionAttemptId == attemptId else { return }
                disconnectSync(nextState: .error("Host key for \(cleanHost) was not approved"))
                return
            }
            guard connectionAttemptId == attemptId else { return }
            hostKeyChecking = approved
        }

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
            hostKeyChecking: hostKeyChecking,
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
            reconcileDeadPoolWorkers()
            ensurePoolCapacity(config: cfg, attemptId: attemptId)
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
        activeLibsshConfig = config
        sshSession = SocketSession(config: config, knownHostsPath: store.knownHostsPath, delegate: self)
    }

    /// Reconnect backoff ladder shared by the OpenSSH pool and the CSSH fallback, in seconds.
    nonisolated static func reconnectDelaySeconds(attempt: Int) -> UInt64 {
        let ladder: [UInt64] = [1, 2, 4, 8, 12]
        return ladder[min(max(attempt, 0), ladder.count - 1)]
    }

    /// True when the libssh2/CSSH session is serving traffic, rather than having been a temporary
    /// setup session that handed off to an OpenSSH pool.
    private var isLibsshTransportActive: Bool {
        guard let transport = tunnelTransport else { return false }
        if case .libssh2 = transport { return true }
        return false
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
        if activeProfile != nil || state.isConnected || state.isBusy {
            let event: String
            let reason: String
            switch nextState {
            case .error(let message):
                event = "error_disconnect"
                reason = message
            case .disconnected:
                event = "disconnect"
                reason = "session disconnected or reset"
            case .connecting(let step):
                event = "reconnect_reset"
                reason = step
            case .reconnecting(let step):
                event = "reconnecting"
                reason = step
            case .connected:
                event = "disconnect"
                reason = "state transition"
            }
            recordInterruptionLog(event: event, reason: reason)
        }

        connectionAttemptId = UUID()
        isReconnecting = false
        respawnsInFlight = 0
        isRefreshingPool = false
        poolEpoch &+= 1
        reconnectTask?.cancel()
        reconnectTask = nil
        // Release any CSSH reconnect attempt still parked on its connect outcome, and make sure
        // its delegate callbacks can no longer be mistaken for the live session.
        libsshReconnectAwaiter?.finish(remoteIP: nil)
        libsshReconnectAwaiter = nil
        if let pending = libsshReconnectSession {
            libsshReconnectSession = nil
            pending.shutdown()
        }
        activeLibsshConfig = nil
        trafficBaseTx = 0
        trafficBaseRx = 0
        resolveHostKeyPrompt(accepted: false)
        resolveSecretPrompt(value: nil)
        throughputTimer?.invalidate()
        throughputTimer = nil
        throughputSamples.removeAll()
        currentTxRateBps = 0
        currentRxRateBps = 0
        lastSampledTx = 0
        lastSampledRx = 0
        pathMonitor?.cancel()
        pathMonitor = nil
        removeSleepWakeObservers()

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
                // Never overwrite an active prompt without resolving its continuation first.
                if self.hostKeyPrompt != nil {
                    self.resolveHostKeyPrompt(accepted: false)
                }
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
                // Never overwrite an active prompt without resolving its continuation first.
                if self.secretPrompt != nil {
                    self.resolveSecretPrompt(value: nil)
                }
                self.secretPrompt = SecretPrompt(title: title, message: message, continuation: cont)
            }
        }
    }

    nonisolated func sessionConnected(session: SocketSession, remoteIP: String) async {
        await MainActor.run {
            // A reconnect attempt hands its result to the waiting loop rather than bringing up
            // a second tunnel on top of the existing one.
            if self.libsshReconnectSession === session {
                self.libsshReconnectAwaiter?.finish(remoteIP: remoteIP)
                return
            }
            guard self.sshSession === session, let profile = self.activeProfile else { return }
            let attemptId = self.connectionAttemptId
            Task { @MainActor in
                await self.startProxyAndTunnel(session: session, profile: profile, remoteIP: remoteIP, attemptId: attemptId)
            }
        }
    }

    nonisolated func sessionDisconnected(session: SocketSession, reason: String) async {
        await MainActor.run {
            if self.libsshReconnectSession === session {
                self.appendLog("[CSSH] Reconnect attempt failed: \(reason)")
                self.libsshReconnectAwaiter?.finish(remoteIP: nil)
                return
            }
            guard self.sshSession === session else { return }
            self.appendLog("SSH disconnected: \(reason)")

            // Only the live CSSH transport is worth reconnecting. A setup session that already
            // handed off to an OpenSSH pool has had `sshSession` cleared, so it never gets here.
            if self.isLibsshTransportActive,
               self.activeProfile?.autoReconnect == true,
               let config = self.activeLibsshConfig,
               self.state.isConnected || self.isReconnecting {
                self.startLibsshReconnectLoop(config: config, attemptId: self.connectionAttemptId)
                return
            }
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
            hostKeyChecking: config.hostKeyChecking,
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
        // Ignore exits from workers that were never registered in the live pool (e.g. failed
        // launches during reconnect) or that belong to a superseded connection attempt.
        guard connectionAttemptId == attemptId,
              openSshProcesses.contains(where: { $0 === proc }) else {
            return
        }
        openSshProcesses.removeAll { $0 === proc }
        openSshPool?.remove(port: proc.socksPort)
        let remaining = openSshPool?.count ?? 0

        guard state.isConnected || isReconnecting else { return }

        if isRefreshingPool {
            appendLog("[ssh] worker :\(proc.socksPort) exited (code \(code)) during network refresh; \(remaining) active")
            return
        }

        if remaining > 0 {
            appendLog("[ssh] worker :\(proc.socksPort) exited (code \(code)); \(remaining) active — respawning replacement")
            recordInterruptionLog(
                event: "worker_exit",
                reason: "worker :\(proc.socksPort) exited (code \(code)), \(remaining) remaining"
            )
            if let cfg = activeOpenSshConfig {
                ensurePoolCapacity(config: cfg, attemptId: attemptId)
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

    /// Exponential backoff for replacing a single pool worker: 0.5s doubling to a 30s cap, with ±20% jitter
    /// so simultaneous replacements do not retry in lockstep.
    nonisolated static func workerRespawnDelay(attempt: Int, jitter: Double = Double.random(in: -0.2...0.2)) -> TimeInterval {
        let base = min(30.0, 0.5 * pow(2.0, Double(min(max(attempt, 0), 10))))
        return base * (1 + jitter)
    }

    private func reconcileDeadPoolWorkers() {
        let dead = openSshProcesses.filter { !$0.isRunning }
        guard !dead.isEmpty else { return }
        for proc in dead {
            openSshProcesses.removeAll { $0 === proc }
            openSshPool?.remove(port: proc.socksPort)
        }
    }

    private func canMaintainPool(attemptId: UUID) -> Bool {
        connectionAttemptId == attemptId && state.isConnected && !isReconnecting && !isRefreshingPool
    }

    /// Replaces every worker after a network change that may have silently broken their TCP paths.
    /// Existing workers keep serving until the fresh pool is up, so local listeners and utun stay intact;
    /// if the fresh pool cannot start, the existing workers are kept.
    private func refreshOpenSshPool(config: ActiveOpenSshConfig, attemptId: UUID, reason: String) {
        guard connectionAttemptId == attemptId, state.isConnected, !isReconnecting, !isRefreshingPool,
              openSshPool != nil else { return }
        isRefreshingPool = true
        appendLog("[ssh] \(reason); starting fresh workers before retiring existing ones")
        recordInterruptionLog(event: "pool_refresh", reason: reason)
        Task { @MainActor in
            let fresh: [OpenSshTunnelProcess]
            do {
                fresh = try await self.launchOpenSshPool(config: config, attemptId: attemptId)
            } catch {
                guard self.connectionAttemptId == attemptId else { return }
                self.isRefreshingPool = false
                if (self.openSshPool?.count ?? 0) == 0 {
                    if self.activeProfile?.autoReconnect == true {
                        self.appendLog("[ssh] fresh workers failed (\(error.localizedDescription)); no existing workers remain — auto-reconnecting")
                        self.startReconnectLoop(config: config, attemptId: attemptId)
                    } else {
                        self.appendLog("[ssh] fresh workers failed (\(error.localizedDescription)); no existing workers remain")
                        self.disconnectSync(nextState: .error("OpenSSH exited: \(error.localizedDescription)"))
                    }
                } else {
                    self.appendLog("[ssh] fresh workers failed (\(error.localizedDescription)); keeping existing workers")
                    self.ensurePoolCapacity(config: config, attemptId: attemptId)
                }
                return
            }
            guard self.connectionAttemptId == attemptId, self.state.isConnected, !self.isReconnecting else {
                fresh.forEach { $0.stop() }
                return
            }
            self.isRefreshingPool = false
            self.poolEpoch &+= 1
            self.respawnsInFlight = 0
            let retired = self.openSshProcesses
            self.openSshProcesses = fresh
            self.openSshPool?.replaceAll(ports: fresh.map(\.socksPort))
            retired.forEach { $0.stop() }
            self.appendLog("[ssh] network refresh complete (\(fresh.count) fresh workers, \(retired.count) retired)")
            self.ensurePoolCapacity(config: config, attemptId: attemptId)
        }
    }

    nonisolated static func shouldAcceptRespawnedWorker(
        canMaintain: Bool,
        expectedEpoch: UInt64,
        currentEpoch: UInt64,
        activeCount: Int,
        targetCount: Int
    ) -> Bool {
        canMaintain && expectedEpoch == currentEpoch && activeCount < targetCount
    }

    /// Launches replacement workers until the pool is back at its configured size. Workers already being
    /// launched are counted so concurrent exits never overshoot the pool size.
    private func ensurePoolCapacity(config: ActiveOpenSshConfig, attemptId: UUID) {
        guard canMaintainPool(attemptId: attemptId) else { return }
        let missing = config.poolSize - (openSshPool?.count ?? 0) - respawnsInFlight
        guard missing > 0 else { return }
        for _ in 0..<missing {
            respawnWorker(config: config, attemptId: attemptId)
        }
    }

    private func respawnWorker(config: ActiveOpenSshConfig, attemptId: UUID) {
        let knownHosts = [store.knownHostsPath, SshKeyDiscovery.userKnownHostsPath]
        let respawnEpoch = poolEpoch
        respawnsInFlight += 1
        Task { @MainActor in
            defer {
                if self.connectionAttemptId == attemptId && self.poolEpoch == respawnEpoch {
                    self.respawnsInFlight = max(0, self.respawnsInFlight - 1)
                }
            }
            var attempt = 0
            while true {
                let delay = Self.workerRespawnDelay(attempt: attempt)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard Self.shouldAcceptRespawnedWorker(
                    canMaintain: self.canMaintainPool(attemptId: attemptId),
                    expectedEpoch: respawnEpoch,
                    currentEpoch: self.poolEpoch,
                    activeCount: self.openSshPool?.count ?? 0,
                    targetCount: config.poolSize
                ) else { return }
                let needsControlMaster = self.openSshProcesses.allSatisfy { $0.controlSocketPath == nil }
                do {
                    let proc = try await self.launchSingleOpenSshWorker(
                        config: config,
                        knownHosts: knownHosts,
                        isPrimary: needsControlMaster,
                        attemptId: attemptId
                    )
                    guard Self.shouldAcceptRespawnedWorker(
                        canMaintain: self.canMaintainPool(attemptId: attemptId),
                        expectedEpoch: respawnEpoch,
                        currentEpoch: self.poolEpoch,
                        activeCount: self.openSshPool?.count ?? 0,
                        targetCount: config.poolSize
                    ) else {
                        proc.stop()
                        return
                    }
                    self.openSshProcesses.append(proc)
                    self.openSshPool?.add(port: proc.socksPort)
                    self.appendLog("[ssh] replacement worker ready on :\(proc.socksPort) (\(self.openSshPool?.count ?? 0)/\(config.poolSize) active)")
                    return
                } catch {
                    guard self.canMaintainPool(attemptId: attemptId) else { return }
                    attempt += 1
                    let next = Self.workerRespawnDelay(attempt: attempt, jitter: 0)
                    self.appendLog("[ssh] worker respawn attempt #\(attempt) failed: \(error.localizedDescription); retrying in ~\(Int(next.rounded()))s")
                }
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
        recordInterruptionLog(event: "openssh_reconnect_start", reason: "all OpenSSH workers exited")

        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor in
            var retryIdx = 0
            while !Task.isCancelled && self.connectionAttemptId == attemptId && self.isReconnecting {
                let waitSec = Self.reconnectDelaySeconds(attempt: retryIdx)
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
                    self.poolEpoch &+= 1
                    self.respawnsInFlight = 0
                    self.openSshProcesses = procs
                    self.openSshPool?.replaceAll(ports: procs.map(\.socksPort))
                    self.socksServer?.setKillSwitchBlocking(false)
                    self.httpProxyServer?.setKillSwitchBlocking(false)
                    self.isReconnecting = false
                    let socksPort = Int(self.socksServer?.port ?? UInt16(self.activeProfile?.socksPort ?? 1088))
                    let remoteIP = self.activeRemoteIP ?? config.hostname
                    self.state = .connected(utunName: self.activeUtunName, remoteIP: remoteIP, socksPort: socksPort)
                    self.appendLog("[ssh] Auto-reconnected OpenSSH pool (\(procs.count) workers)")
                    self.ensurePoolCapacity(config: config, attemptId: attemptId)
                    return
                } catch {
                    self.appendLog("[ssh] Reconnect attempt #\(retryIdx) failed: \(error.localizedDescription)")
                    if retryIdx >= 3,
                       self.store.autoFailover,
                       self.store.profiles.count > 1,
                       let nextProfile = self.nextFailoverProfile(after: self.activeProfile?.id) {
                        self.appendLog("[VPN] Auto-failing over to backup VPS: \(nextProfile.name) (\(nextProfile.hostname))")
                        self.store.selectedProfileId = nextProfile.id
                        self.disconnectSync(nextState: .disconnected)
                        self.connect(profile: nextProfile)
                        return
                    }
                }
            }
        }
    }

    /// Rebuilds the CSSH session behind the live transport, using the same backoff ladder and
    /// failover policy as the OpenSSH pool.
    ///
    /// Unlike the pool, the local listeners are rebound rather than kept up: `TunnelTransport`
    /// holds a specific `SocketSession`, so a replacement session requires new proxy servers on
    /// the same ports. A helper-managed utun stays running throughout and reconnects to the SOCKS
    /// listener once it is back.
    private func startLibsshReconnectLoop(config: SshTargetConfig, attemptId: UUID) {
        guard !isReconnecting else { return }
        isReconnecting = true
        if activeProfile?.killSwitch == true {
            socksServer?.setKillSwitchBlocking(true)
            httpProxyServer?.setKillSwitchBlocking(true)
            appendLog("[VPN] Kill switch engaged while reconnecting the CSSH session")
        }
        state = .reconnecting("SSH session lost, retrying...")
        recordInterruptionLog(event: "cssh_reconnect_start", reason: "CSSH session lost")

        // The dead session cannot carry flows; drop it so nothing keeps dialing through it.
        if let dead = sshSession {
            sshSession = nil
            dead.shutdown()
        }

        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor in
            var attempt = 0
            while !Task.isCancelled && self.connectionAttemptId == attemptId && self.isReconnecting {
                let waitSec = Self.reconnectDelaySeconds(attempt: attempt)
                attempt += 1
                self.state = .reconnecting("Attempt #\(attempt) in \(waitSec)s...")
                try? await Task.sleep(nanoseconds: waitSec * 1_000_000_000)
                guard !Task.isCancelled, self.connectionAttemptId == attemptId, self.isReconnecting else { return }

                self.state = .reconnecting("Reconnecting SSH session (attempt #\(attempt))...")
                let session = await self.attemptLibsshConnect(config: config, attemptId: attemptId)
                guard self.connectionAttemptId == attemptId, self.isReconnecting else {
                    session?.session.shutdown()
                    return
                }

                guard let session else {
                    if attempt >= 3,
                       self.store.autoFailover,
                       self.store.profiles.count > 1,
                       let nextProfile = self.nextFailoverProfile(after: self.activeProfile?.id) {
                        self.appendLog("[VPN] Auto-failing over to backup VPS: \(nextProfile.name) (\(nextProfile.hostname))")
                        self.store.selectedProfileId = nextProfile.id
                        self.disconnectSync(nextState: .disconnected)
                        self.connect(profile: nextProfile)
                        return
                    }
                    continue
                }

                guard let profile = self.activeProfile else {
                    session.session.shutdown()
                    return
                }
                self.sshSession = session.session
                self.rebindLibsshTransport(
                    session: session.session,
                    remoteIP: session.remoteIP,
                    profile: profile,
                    attemptId: attemptId
                )
                return
            }
        }
    }

    /// Creates one replacement CSSH session and waits for it to authenticate, fail, or time out.
    private func attemptLibsshConnect(
        config: SshTargetConfig,
        attemptId: UUID
    ) async -> (session: SocketSession, remoteIP: String)? {
        let awaiter = LibsshConnectAwaiter()
        // Assigned before any suspension point, so the delegate cannot report back first.
        let session = SocketSession(config: config, knownHostsPath: store.knownHostsPath, delegate: self)
        libsshReconnectAwaiter = awaiter
        libsshReconnectSession = session

        let timeout = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.libsshConnectTimeoutSeconds * 1_000_000_000)
            awaiter.finish(remoteIP: nil)
        }

        let remoteIP = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            awaiter.park(cont)
        }

        timeout.cancel()
        if libsshReconnectAwaiter === awaiter {
            libsshReconnectAwaiter = nil
        }
        if libsshReconnectSession === session {
            libsshReconnectSession = nil
        }

        // Guard against a session that dropped after `sessionConnected` finished the awaiter
        // but before this task resumed on the main actor.
        guard connectionAttemptId == attemptId, let remoteIP, !session.isClosed else {
            resolveHostKeyPrompt(accepted: false)
            resolveSecretPrompt(value: nil)
            session.shutdown()
            return nil
        }
        return (session, remoteIP)
    }

    /// Points the proxy layer at a replacement CSSH session, rebinding the same local ports.
    private func rebindLibsshTransport(
        session: SocketSession,
        remoteIP: String,
        profile: VPNProfile,
        attemptId: UUID
    ) {
        guard connectionAttemptId == attemptId else {
            session.shutdown()
            return
        }

        // Preserve the running byte totals across the listener swap.
        trafficBaseTx = bytesSent
        trafficBaseRx = bytesReceived

        for forwarder in portForwarders.values {
            forwarder.stop()
        }
        portForwarders.removeAll()
        activeForwardIds.removeAll()
        httpProxyServer?.stop()
        httpProxyServer = nil
        activeHttpPort = nil
        socksServer?.stop()
        socksServer = nil

        let transport = TunnelTransport.libssh2(session)
        tunnelTransport = transport
        activeRemoteIP = remoteIP

        do {
            let started = try startLocalProxies(transport: transport, profile: profile)
            isReconnecting = false
            socksServer?.setKillSwitchBlocking(false)
            httpProxyServer?.setKillSwitchBlocking(false)
            state = .connected(
                utunName: activeUtunName,
                remoteIP: remoteIP,
                socksPort: Int(started.socksPort)
            )
            appendLog("[CSSH] Reconnected SSH session and rebound local proxies")
        } catch {
            appendLog("[CSSH] Reconnected but could not rebind local proxies: \(error.localizedDescription)")
            disconnectSync(nextState: .error(error.localizedDescription))
        }
    }

    private func nextFailoverProfile(after failedId: UUID?) -> VPNProfile? {
        guard store.profiles.count > 1 else { return nil }
        guard let failedId,
              let idx = store.profiles.firstIndex(where: { $0.id == failedId }) else {
            return store.profiles.first
        }
        let nextIdx = (idx + 1) % store.profiles.count
        return store.profiles[nextIdx]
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
                // CSSH has already verified this host's key and persisted it (HostKeyPolicy's
                // `alreadyVerifiedThisSession` case), so OpenSSH must require that key rather
                // than silently recording whatever it is offered now.
                hostKeyChecking: .strict,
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
                    self.activeLibsshConfig = nil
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
        if transport != nil, let cfg = activeOpenSshConfig {
            reconcileDeadPoolWorkers()
            ensurePoolCapacity(config: cfg, attemptId: attemptId)
        }
    }

    /// Starts the SOCKS5 and HTTP proxy listeners over `transport` and attaches the port forwards.
    ///
    /// Shared by initial bring-up and by CSSH reconnect, which rebinds the same ports onto a
    /// replacement session. Throws only when the SOCKS5 listener cannot start; a failed HTTP
    /// listener is logged and the session continues without it, as before.
    @discardableResult
    private func startLocalProxies(transport: TunnelTransport, profile: VPNProfile) throws -> (socksPort: UInt16, httpPort: UInt16?) {
        let port = UInt16(clamping: max(1024, min(65535, profile.socksPort)))

        final class ServerRef: @unchecked Sendable {
            weak var value: Socks5Server?
        }
        let serverRef = ServerRef()

        let server = Socks5Server(
            port: port,
            transport: transport,
            dnsServers: profile.dnsServers,
            enableUdpRelay: profile.enableUdpRelay,
            udpgwPort: UInt16(clamping: max(1, min(65535, profile.udpgwPort)))
        ) { [weak self] conns, tx, rx in
            Task { @MainActor in
                // Ignore late stats tasks queued by a previous server before stop()/rebind.
                guard let self, let expected = serverRef.value, self.socksServer === expected else { return }
                self.activeConnections = conns
                // Counters are offset so a listener rebind during reconnect does not appear
                // to the user as the session's totals resetting to zero.
                self.bytesSent = self.trafficBaseTx &+ tx
                self.bytesReceived = self.trafficBaseRx &+ rx
            }
        }
        serverRef.value = server

        do {
            try server.start()
            self.socksServer = server
        } catch {
            appendLog("Failed to start SOCKS5 proxy: \(error.localizedDescription)")
            throw error
        }

        let desiredHttpPort = UInt16(clamping: max(1024, min(65535, profile.httpProxyPort)))
        let resolvedHttpPort = desiredHttpPort == port ? UInt16(port == 65535 ? 65534 : port + 1) : desiredHttpPort
        let httpServer = HttpProxyServer(
            port: resolvedHttpPort,
            socksPort: port,
            transport: transport,
            pacBypassLAN: profile.bypassLAN,
            pacBypassCIDRs: profile.customBypassCIDRs,
            onTraffic: { [weak server] queue, sent, received in
                server?.addTraffic(on: queue, sent: sent, received: received)
            }
        )
        var startedHttpPort: UInt16?
        do {
            try httpServer.start()
            self.httpProxyServer = httpServer
            self.activeHttpPort = Int(resolvedHttpPort)
            startedHttpPort = resolvedHttpPort
            appendLog("[HTTP] Proxy + PAC ready on 127.0.0.1:\(resolvedHttpPort) (/proxy.pac)")
        } catch {
            appendLog("[HTTP] Proxy disabled: \(error.localizedDescription)")
        }

        syncPortForwards(profile.portForwards)
        return (port, startedHttpPort)
    }

    private func finishTunnelBringUp(transport chosenTransport: TunnelTransport, profile: VPNProfile, remoteIP: String, attemptId: UUID) async {
        let port = UInt16(clamping: max(1024, min(65535, profile.socksPort)))
        self.tunnelTransport = chosenTransport
        self.activeRemoteIP = remoteIP

        let resolvedHttpPort: UInt16
        do {
            let started = try startLocalProxies(transport: chosenTransport, profile: profile)
            self.startThroughputSampler()
            resolvedHttpPort = started.httpPort ?? UInt16(clamping: max(1024, min(65535, profile.httpProxyPort)))
        } catch {
            disconnectSync(nextState: .error(error.localizedDescription))
            return
        }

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
        helper.onNetworkRefresh = { [weak self] in
            Task { @MainActor in
                guard let self,
                      self.connectionAttemptId == attemptId,
                      self.activeProfile?.autoReconnect == true,
                      let cfg = self.activeOpenSshConfig,
                      self.state.isConnected,
                      !self.isReconnecting,
                      !self.isRefreshingPool else { return }
                self.refreshOpenSshPool(config: cfg, attemptId: attemptId, reason: "physical gateway changed")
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
                    proxyCidrs: proxyCidrs,
                    dnsServers: profile.dnsServers
                )
                guard self.connectionAttemptId == attemptId else {
                    helper.stop()
                    return
                }
                self.refreshHelperStatus()
                self.activeUtunName = utunName
                self.appendLog("System-wide VPN active on \(utunName) (bypassing \(remoteIP))")
                self.state = .connected(utunName: utunName, remoteIP: remoteIP, socksPort: Int(port))
                self.reconcileDeadPoolWorkers()
                if let cfg = self.activeOpenSshConfig {
                    self.ensurePoolCapacity(config: cfg, attemptId: attemptId)
                }
                self.startConnectivityObservers(attemptId: attemptId)
            } catch {
                guard self.connectionAttemptId == attemptId else { return }
                self.refreshHelperStatus()
                self.appendLog("Failed to start utun VPN: \(error.localizedDescription)")
                self.disconnectSync(nextState: .error(error.localizedDescription))
            }
        }
    }

    /// Sleeps shorter than this keep their workers; longer sleeps commonly outlive NAT/server TCP state.
    private static let wakeRefreshThreshold: TimeInterval = 60
    /// Ceiling on one CSSH reconnect attempt. Generous, because keyboard-interactive profiles
    /// have to wait for the user to answer the challenge prompt.
    private static let libsshConnectTimeoutSeconds: UInt64 = 90

    private func startConnectivityObservers(attemptId: UUID) {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        lastPathSnapshot = nil
        monitor.pathUpdateHandler = { [weak self] path in
            let snapshot = NetworkPathSnapshot(
                isUp: path.status == .satisfied,
                interfaces: NetworkPathSnapshot.uplinkInterfaces(from: path.availableInterfaces.map(\.name))
            )
            Task { @MainActor [weak self] in
                guard let self, self.connectionAttemptId == attemptId else { return }
                guard let previous = self.lastPathSnapshot else {
                    self.lastPathSnapshot = snapshot
                    return
                }
                guard snapshot != previous else { return }
                self.lastPathSnapshot = snapshot
                self.appendLog("[Network] Path changed (\(snapshot.summary))")

                // System Proxy mode configures per-service settings, so a newly joined or
                // newly primary service would otherwise carry no proxy and egress directly.
                if self.systemProxyActive, snapshot.isUp,
                   let profile = self.activeProfile,
                   let socksPort = self.socksServer?.port,
                   let httpPort = self.activeHttpPort {
                    let added = self.systemProxyManager.reapplyToNewServices(
                        socksPort: socksPort,
                        httpPort: UInt16(clamping: httpPort),
                        bypassLAN: profile.bypassLAN,
                        customBypassCIDRs: profile.customBypassCIDRs
                    )
                    if !added.isEmpty {
                        self.appendLog("[System Proxy] Extended proxy settings to \(added.joined(separator: ", "))")
                    }
                }

                guard snapshot.isUp,
                      self.activeProfile?.autoReconnect == true,
                      let cfg = self.activeOpenSshConfig,
                      !self.isReconnecting,
                      !self.isRefreshingPool else { return }
                if (self.openSshPool?.count ?? 0) == 0 {
                    self.startReconnectLoop(config: cfg, attemptId: attemptId)
                } else if NetworkPathSnapshot.requiresWorkerRefresh(from: previous, to: snapshot) {
                    self.refreshOpenSshPool(config: cfg, attemptId: attemptId, reason: "network path changed")
                }
            }
        }
        monitor.start(queue: probeQueue)
        self.pathMonitor = monitor

        removeSleepWakeObservers()
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        self.sleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sleptAt = Date()
            }
        }
        self.wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.connectionAttemptId == attemptId else { return }
                let sleptFor = self.sleptAt.map { Date().timeIntervalSince($0) } ?? 0
                self.sleptAt = nil
                self.appendLog("[System] Woke from sleep (\(Int(sleptFor))s); verifying SSH tunnel")
                guard self.activeProfile?.autoReconnect == true,
                      let cfg = self.activeOpenSshConfig,
                      !self.isReconnecting,
                      !self.isRefreshingPool else { return }
                if (self.openSshPool?.count ?? 0) == 0 {
                    self.startReconnectLoop(config: cfg, attemptId: attemptId)
                } else if sleptFor >= Self.wakeRefreshThreshold {
                    self.refreshOpenSshPool(config: cfg, attemptId: attemptId, reason: "woke after \(Int(sleptFor))s sleep")
                }
            }
        }
    }

    private func removeSleepWakeObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        if let wakeObserver {
            workspaceCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let sleepObserver {
            workspaceCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        sleptAt = nil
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
            switch result {
            case .success(let body):
                self.tunnelTestResult = "Tunnel OK (\(elapsedMs)ms) -> Egress IP: \(body) · Measuring speed..."
                let speedSummary = await self.performSocksSpeedProbe(socksPort: socksPort)
                let msg = speedSummary.map { "Tunnel OK (\(elapsedMs)ms) -> Egress IP: \(body) · \($0)" }
                    ?? "Tunnel OK (\(elapsedMs)ms) -> Egress IP: \(body)"
                self.isTestingTunnel = false
                self.tunnelTestResult = msg
                self.appendLog("[Verify] \(msg)")
            case .failure(let error):
                self.isTestingTunnel = false
                let msg = "Tunnel FAILED (\(elapsedMs)ms): \(error.localizedDescription)"
                self.tunnelTestResult = msg
                self.appendLog("[Verify] \(msg)")
            }
        }
    }

    private func startThroughputSampler() {
        throughputTimer?.invalidate()
        lastSampledTx = bytesSent
        lastSampledRx = bytesReceived
        throughputSamples = []
        throughputTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let txDelta = self.bytesSent >= self.lastSampledTx ? Double(self.bytesSent - self.lastSampledTx) : 0
                let rxDelta = self.bytesReceived >= self.lastSampledRx ? Double(self.bytesReceived - self.lastSampledRx) : 0
                self.lastSampledTx = self.bytesSent
                self.lastSampledRx = self.bytesReceived
                self.currentTxRateBps = txDelta
                self.currentRxRateBps = rxDelta
                self.throughputSamples.append(ThroughputSample(timestamp: Date(), txBytesPerSec: txDelta, rxBytesPerSec: rxDelta))
                if self.throughputSamples.count > 45 {
                    self.throughputSamples.removeFirst(self.throughputSamples.count - 45)
                }
            }
        }
    }

    private func performSocksSpeedProbe(socksPort: UInt16) async -> String? {
        do {
            let (conn, leftover) = try await Socks5Dialer.openStream(
                to: "speed.cloudflare.com",
                port: 80,
                viaSocksPort: socksPort,
                queue: probeQueue,
                timeoutSeconds: 5.0
            )
            defer { conn.cancel() }

            final class SpeedState: @unchecked Sendable {
                let lock = NSLock()
                var bytes = 0
                var done = false
            }

            let state = SpeedState()
            state.bytes = leftover.count
            let start = Date()

            return await withCheckedContinuation { cont in
                let finish: (String?) -> Void = { summary in
                    let shouldResume = state.lock.withLock { () -> Bool in
                        if state.done { return false }
                        state.done = true
                        return true
                    }
                    if shouldResume { cont.resume(returning: summary) }
                }

                probeQueue.asyncAfter(deadline: .now() + 5.0) {
                    let count = state.lock.withLock { state.bytes }
                    if count > 65_536 {
                        let mbps = (Double(count) * 8.0) / (5.0 * 1_000_000.0)
                        finish(String(format: "Speed: %.1f Mbps", mbps))
                    } else {
                        finish(nil)
                    }
                }

                func recvLoop() {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                        if let data, !data.isEmpty {
                            state.lock.withLock { state.bytes += data.count }
                        }
                        if isComplete || error != nil {
                            let elapsed = max(0.05, Date().timeIntervalSince(start))
                            let total = state.lock.withLock { state.bytes }
                            if total > 32_768 {
                                let mbps = (Double(total) * 8.0) / (elapsed * 1_000_000.0)
                                finish(String(format: "Speed: %.1f Mbps", mbps))
                            } else {
                                finish(nil)
                            }
                            return
                        }
                        recvLoop()
                    }
                }

                let req = Data("GET /__down?bytes=1048576 HTTP/1.1\r\nHost: speed.cloudflare.com\r\nConnection: close\r\n\r\n".utf8)
                conn.send(content: req, completion: .contentProcessed { err in
                    if err != nil {
                        finish(nil)
                    } else {
                        recvLoop()
                    }
                })
            }
        } catch {
            return nil
        }
    }

    // MARK: - VPS TCP BBR Inspection & Tuning

    func checkVpsBbr(for profile: VPNProfile) {
        runVpsSshCommand(
            profile: profile,
            remoteCmd: "sysctl -n net.ipv4.tcp_congestion_control net.core.default_qdisc 2>/dev/null | tr '\n' ' '; uname -r",
            isApply: false
        )
    }

    func enableVpsBbr(for profile: VPNProfile) {
        let cmd = """
        SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo -n"; \
        $SUDO sh -c 'cat >/etc/sysctl.d/99-swiftsshvpn-bbr.conf <<EOF
        net.core.default_qdisc=fq
        net.ipv4.tcp_congestion_control=bbr
        net.ipv4.tcp_rmem=4096 87380 33554432
        net.ipv4.tcp_wmem=4096 65536 33554432
        EOF
        sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/99-swiftsshvpn-bbr.conf' && \
        sysctl -n net.ipv4.tcp_congestion_control net.core.default_qdisc | tr '\n' ' '
        """
        runVpsSshCommand(profile: profile, remoteCmd: cmd, isApply: true)
    }

    private func runVpsSshCommand(profile: VPNProfile, remoteCmd: String, isApply: Bool) {
        guard !isCheckingBBR, let spec = makeSshTerminalLaunchSpec(for: profile) else { return }
        isCheckingBBR = true
        bbrStatus = isApply ? "Applying fq + bbr on \(profile.hostname)..." : "Checking TCP congestion control..."

        // Replace `-t` interactive flag with batch command execution
        let filteredArgs = SshTerminalLaunchSpec.batchArgs(fromInteractive: spec.args, remoteCommand: remoteCmd)
        var envDict: [String: String] = [:]
        for item in spec.environment {
            if let eq = item.firstIndex(of: "=") {
                envDict[String(item[..<eq])] = String(item[item.index(after: eq)...])
            }
        }
        let askpassDir = spec.askpassDir
        let executable = spec.executable
        let environmentCopy = envDict

        Task.detached { [weak self] in
            defer {
                if let askpassDir {
                    try? FileManager.default.removeItem(at: askpassDir)
                }
            }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = filteredArgs
            proc.environment = environmentCopy
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            proc.standardInput = FileHandle.nullDevice

            var exitCode: Int32 = -1
            var outText = ""
            var errText = ""
            do {
                try proc.run()
                proc.waitUntilExit()
                exitCode = proc.terminationStatus
                outText = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            } catch {
                errText = error.localizedDescription
            }

            let finalCode = exitCode
            let finalOut = outText
            let finalErr = errText
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isCheckingBBR = false
                if finalCode == 0 && !finalOut.isEmpty {
                    let msg = isApply ? "VPS BBR enabled: \(finalOut)" : "VPS TCP: \(finalOut)"
                    self.bbrStatus = msg
                    self.appendLog("[BBR] \(msg)")
                } else {
                    let reason = finalErr.isEmpty ? "exit \(finalCode)" : finalErr
                    let msg = isApply
                        ? "BBR enable failed (needs root/passwordless sudo): \(reason)"
                        : "BBR check failed: \(reason)"
                    self.bbrStatus = msg
                    self.appendLog("[BBR] \(msg)")
                }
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

    private func recordInterruptionLog(event: String, reason: String) {
        let endpoint = activeProfile.map { "\($0.username)@\($0.hostname):\($0.port)" }
        let written = DisconnectLogRecorder.writeToDefaultLocations(
            event: event,
            reason: reason,
            profileName: activeProfile?.name,
            endpoint: endpoint,
            mode: activeProfile?.proxyMode.rawValue,
            utunName: activeUtunName,
            bytesSent: bytesSent,
            bytesReceived: bytesReceived,
            logs: logs
        )
        if let first = written.first {
            appendLog("[Log] Saved \(event) snapshot -> \(first.path)")
        }
    }

    func appendLog(_ text: String) {
        let timestamp = Self.logTimeFormatter.string(from: Date())
        logs.append("[\(timestamp)] \(text)")
        if logs.count > 300 {
            logs.removeFirst(logs.count - 300)
        }
    }
}
