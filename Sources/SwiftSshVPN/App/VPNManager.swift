import Foundation
import SwiftUI
import Network
import AppKit
import CFNetwork
import FileTransfer
import HelperAuthorization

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
    let attemptId: UUID
    let hostname: String
    let port: Int
    let fingerprint: String
    let mismatch: Bool
    let continuation: CheckedContinuation<Bool, Never>
}

struct SecretPrompt: Identifiable {
    let id = UUID()
    let attemptId: UUID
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

    /// Converts interactive terminal args into an SFTP session on a connection of its own. Our
    /// options come first because ssh uses the first value it sees for each option.
    static func sftpArgs(fromInteractive args: [String], canPrompt: Bool) -> [String] {
        var options = args.filter { $0 != "-t" }
        guard let destination = options.popLast() else { return [] }
        var first = [
            // Nothing from ~/.ssh/config may forward ports, run commands or print here.
            "-T", "-a", "-x",
            "-o", "ClearAllForwardings=yes",
            "-o", "PermitLocalCommand=no",
            "-o", "RemoteCommand=none",
            "-o", "ControlPath=none",
            "-o", "NumberOfPasswordPrompts=1",
            "-o", "ConnectTimeout=15",
            // Notices a dead path within about 25 s, so an interrupted transfer can reconnect.
            "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=5",
            "-o", "Compression=no",
            "-o", "IPQoS=throughput",
            "-o", "Ciphers=^aes128-gcm@openssh.com,aes256-gcm@openssh.com,chacha20-poly1305@openssh.com"
        ]
        if !canPrompt { first += ["-o", "BatchMode=yes"] }
        return first + options + ["-s", destination, "sftp"]
    }
}

struct NetworkPathSnapshot: Equatable {
    let isUp: Bool
    let interfaces: Set<String>
    let isExpensive: Bool
    let isConstrained: Bool
    let routeFingerprint: String?

    init(
        isUp: Bool,
        interfaces: Set<String>,
        isExpensive: Bool = false,
        isConstrained: Bool = false,
        routeFingerprint: String? = nil
    ) {
        self.isUp = isUp
        self.interfaces = interfaces
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
        self.routeFingerprint = routeFingerprint
    }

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
        let base = "\(isUp ? "up" : "down"):\(interfaces.sorted().joined(separator: ","))"
        if let routeFingerprint, !routeFingerprint.isEmpty {
            return "\(base)@\(routeFingerprint)"
        }
        return base
    }

    /// The Mac has a physical uplink again after having none. In rounds 16b and 17 this came with
    /// every Wi-Fi switch and with turning Wi-Fi off and on, and never with a USB iPhone.
    static func returnedFromNoUplink(from previous: NetworkPathSnapshot, to current: NetworkPathSnapshot) -> Bool {
        guard current.isUp, !current.interfaces.isEmpty else { return false }
        return !previous.isUp || previous.interfaces.isEmpty
    }

    /// Whether live workers or an active CSSH session may be stranded: the network came back
    /// after being down (or having no physical uplink while a utun held `isUp == true`), an
    /// interface that was present disappeared while at least one uplink remains, the expensive-path
    /// status flipped (e.g., Wi-Fi <-> Personal Hotspot), or the resolved default gateway / route
    /// fingerprint changed on the same interface. Returns false when no physical uplink exists yet,
    /// so we wait for a usable interface rather than launching into `up:`.
    static func requiresWorkerRefresh(from previous: NetworkPathSnapshot, to current: NetworkPathSnapshot) -> Bool {
        guard current.isUp, !current.interfaces.isEmpty else { return false }
        if returnedFromNoUplink(from: previous, to: current) { return true }
        if !previous.interfaces.isSubset(of: current.interfaces) { return true }
        if previous.isExpensive != current.isExpensive { return true }
        if let prevRoute = previous.routeFingerprint,
           let curRoute = current.routeFingerprint,
           prevRoute != curRoute {
            return true
        }
        return false
    }

    static func parseRouteOutput(_ output: String) -> String? {
        var iface: String?
        var gateway: String?
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("interface:") {
                let value = line.dropFirst("interface:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { iface = value }
            } else if line.hasPrefix("gateway:") {
                let value = line.dropFirst("gateway:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { gateway = value }
            }
        }
        guard let iface else { return nil }
        if let gateway, !gateway.isEmpty {
            return "\(iface)/\(gateway)"
        }
        return iface
    }

    static func currentDefaultRouteFingerprint() -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/route")
        proc.arguments = ["-n", "get", "default"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            return parseRouteOutput(text)
        } catch {
            return nil
        }
    }
}

struct PoolEscalationBudget: Equatable, Sendable {
    let cooldownSeconds: TimeInterval
    let windowSeconds: TimeInterval
    let maxEscalationsInWindow: Int
    private(set) var escalationTimestamps: [Date] = []

    init(
        cooldownSeconds: TimeInterval = 20,
        windowSeconds: TimeInterval = 120,
        maxEscalationsInWindow: Int = 2
    ) {
        self.cooldownSeconds = cooldownSeconds
        self.windowSeconds = windowSeconds
        self.maxEscalationsInWindow = maxEscalationsInWindow
    }

    mutating func reset() {
        escalationTimestamps.removeAll()
    }

    mutating func canEscalate(now: Date = Date()) -> Bool {
        prune(now: now)
        if let last = escalationTimestamps.last, now.timeIntervalSince(last) < cooldownSeconds {
            return false
        }
        return escalationTimestamps.count < maxEscalationsInWindow
    }

    mutating func recordEscalation(now: Date = Date()) {
        prune(now: now)
        escalationTimestamps.append(now)
    }

    private mutating func prune(now: Date) {
        escalationTimestamps.removeAll { now.timeIntervalSince($0) >= windowSeconds }
    }
}

enum LibsshFailureClass: String, Equatable, Sendable {
    case hostKeyMismatch = "host_key_mismatch"
    case authenticationFailed = "auth_failed"
    case userCancelled = "user_cancelled"
    case timedOut = "timed_out"
    case networkFailure = "network_failure"
}

enum LibsshConnectOutcome {
    case connected(session: SocketSession, remoteIP: String)
    case failed(classification: LibsshFailureClass, reason: String)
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
    private(set) var failureReason: String?

    func park(_ continuation: CheckedContinuation<String?, Never>) {
        guard !finished else {
            continuation.resume(returning: nil)
            return
        }
        self.continuation = continuation
    }

    /// Resumes the waiting loop with the remote IP on success, or nil on failure or timeout.
    /// Safe to call more than once; later calls are ignored.
    func finish(remoteIP: String?, failureReason: String? = nil) {
        guard !finished else { return }
        finished = true
        self.failureReason = remoteIP == nil ? failureReason : nil
        let cont = continuation
        continuation = nil
        cont?.resume(returning: remoteIP)
    }

    func finishFailure(reason: String) {
        finish(remoteIP: nil, failureReason: reason)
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
    @Published var state: VPNState = .disconnected {
        didSet {
            connectionIndicator.update(isConnected: state.isConnected)
            noteStateTransition(from: oldValue)
        }
    }
    /// Connected or not, for the menu bar icon; changes only when that flips.
    let connectionIndicator = ConnectionIndicator()
    @Published var activeConnections: Int = 0
    @Published var bytesSent: UInt64 = 0
    @Published var bytesReceived: UInt64 = 0
    /// What the log panel shows. It trails `logBuffer` by up to `uiUpdateInterval`.
    @Published private(set) var logs: [String] = []
    /// Every log line as it is written, newest 300; snapshots and support bundles read this.
    private var logBuffer = BoundedLogBuffer(capacity: 300)
    /// Traffic counters from the SOCKS server, waiting for the next UI update.
    private var pendingTraffic: (connections: Int, sent: UInt64, received: UInt64)?
    /// Log lines and traffic counters reach the UI at most this often (see UiUpdateCoalescer).
    static let uiUpdateInterval: TimeInterval = 1.0
    private lazy var uiUpdates = UiUpdateCoalescer(interval: Self.uiUpdateInterval) { [weak self] in
        self?.publishPendingUiState()
    }

    @Published var hostKeyPrompt: HostKeyPrompt?
    @Published var secretPrompt: SecretPrompt?
    @Published var activeForwardIds: Set<UUID> = []
    @Published var isTestingTunnel = false
    @Published var tunnelTestResult: String?
    @Published var isTestingWebsites = false
    @Published var websiteCheckResults: [WebsiteCheckResult] = []
    /// Route label of the most recent website check.
    @Published var websiteCheckPath: String = ""
    @Published var benchmarkHistory: [ThroughputBenchmarkResult] = []
    /// Completed website test runs, newest first; survives disconnects like `benchmarkHistory`.
    @Published var websiteCheckHistory: [WebsiteCheckRun] = []
    @Published var isRunningBenchmark = false
    @Published var benchmarkProgress: String = ""
    @Published var activeHttpPort: Int?
    @Published var systemProxyActive = false
    @Published var helperStatus: PrivilegedHelperStatus = TunnelHelperClient.daemonStatus()
    @Published var isUpdatingHelper = false
    @Published var throughputSamples: [ThroughputSample] = []
    @Published var currentTxRateBps: Double = 0
    @Published var currentRxRateBps: Double = 0
    @Published var bbrStatus: String?
    @Published var isCheckingBBR = false
    @Published var runtimeMetrics: RuntimeMetricsSnapshot = .empty
    @Published var diagnosticEvents: [ConnectionEvent] = []

    let store: ProfileStore
    let supervisor = TunnelSupervisor()
    let eventBuffer = EventRingBuffer()
    let metricsCollector = RuntimeMetricsCollector()

    private var sshSession: SocketSession?
    private var libsshSessionBox: LibsshSessionBox?
    private var openSshProcesses: [OpenSshTunnelProcess] = []
    private var openSshPool: OpenSshPortPool?
    private var tunnelTransport: TunnelTransport?
    private var socksServer: Socks5Server?
    private var httpProxyServer: HttpProxyServer?
    private let systemProxyManager = SystemProxyManager()
    private var portForwarders: [UUID: LocalPortForwarder] = [:]
    private var tunnelHelper: TunnelHelperClient?
    /// What the helper run behind `tunnelHelper` was started with. Nil until it is up.
    private var tunnelRun: TunnelRun?
    /// True while a failover keeps the previous VPS's tunnel up. Nothing serves its SOCKS port
    /// until the next VPS is connected, so traffic sent into it is refused instead of leaving
    /// outside the VPN.
    private var isHoldingTunnel = false {
        didSet {
            guard !isHoldingTunnel else { return }
            heldPathMonitor?.cancel()
            heldPathMonitor = nil
        }
    }
    /// Watches the network while the tunnel is held, when `pathMonitor` is off.
    private var heldPathMonitor: NWPathMonitor?
    private var tunnelHeldSince: Date?
    /// The held run while a failover's replacement for it is starting.
    private var supersededHelper: TunnelHelperClient?
    /// The address the held tunnel's VPS route points at. Names cannot be looked up then.
    private var heldDialAddress: String?
    /// Addresses of the profiles' host names, looked up while connected, for a failover.
    private var knownAddresses: [String: String] = [:]
    /// The coordinated repair in progress (reconnect loop, pool refresh, helper repair), so all
    /// of its events can be grouped. Later stages of the same repair reuse it.
    private(set) var recoveryEpisodeId: UUID?
    private var recoveryEpisodeStartedAt: Date?
    private var recoveryEpisodeKind = ""
    /// Counts pool refreshes. A scheduled fresh-worker retry runs only if no other refresh
    /// started after the one it retries.
    private var poolRefreshSerial: UInt64 = 0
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
    private var consecutiveAllQuarantinedTicks = 0
    private var isProbingPoolLiveness = false
    private var poolEscalationBudget = PoolEscalationBudget()
    /// Component-local HEV/helper repairs allowed per time window, so a long session survives
    /// more than one helper or hev failure while a crash loop still ends in a disconnect.
    private var helperRepairBudget = VPNManager.makeHelperRepairBudget()
    /// When the app last asked the helper to rebuild its bypass routes.
    private var lastRouteRefreshRequestAt: Date?
    private var isRepairingHelper = false
    private var throughputTimer: Timer?
    private var lastSampledTx: UInt64 = 0
    private var lastSampledRx: UInt64 = 0
    private var pathMonitor: NWPathMonitor?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var sleptAt: Date?
    private var lastPathSnapshot: NetworkPathSnapshot?
    /// When the path monitor last reported a change, for judging whether a failed reconnect
    /// attempt overlapped the network settling.
    private var lastPathChangeAt: Date?
    private var pathDebouncer = NetworkPathDebouncer()
    private var debouncedRefreshTask: Task<Void, Never>?
    private var attemptStartedAt = Date()
    /// Connections that failed since a failover began. Nil when the user started the connection.
    private var failoverFailures: Int?
    private var failoverRetryTask: Task<Void, Never>?
    /// True while a fresh worker pool is starting alongside the existing one after a network change.
    private var isRefreshingPool = false
    private var poolEpoch: UInt64 { supervisor.poolEpoch }
    private var respawnsInFlight: Int { supervisor.respawnsInFlight }
    private var connectionAttemptId = UUID()
    private let probeQueue = DispatchQueue(label: "com.swiftsshvpn.probe", qos: .userInitiated)

    init(store: ProfileStore) {
        self.store = store
    }

    func connect(profile: VPNProfile) {
        connect(profile: profile, holdingTunnel: false)
    }

    private func connect(profile: VPNProfile, holdingTunnel: Bool) {
        guard !state.isBusy, !state.isConnected else { return }
        if let refusal = profile.vpnRefusal {
            appendLog("[VPN] Not connecting: \(refusal)")
            if holdingTunnel {
                disconnectSync(nextState: .error(refusal))
            } else {
                state = .error(refusal)
            }
            return
        }
        guard !profile.hostname.trimmingCharacters(in: .whitespaces).isEmpty else {
            if holdingTunnel {
                disconnectSync(nextState: .error("Hostname is empty"))
            } else {
                state = .error("Hostname is empty")
            }
            return
        }

        disconnectSync(nextState: .connecting("Connecting to \(profile.hostname)..."), holdTunnel: holdingTunnel)
        let attemptId = UUID()
        attemptStartedAt = Date()
        metricsCollector.reset()
        connectionAttemptId = attemptId
        supervisor.beginAttempt(id: attemptId)
        poolEscalationBudget.reset()
        activeProfile = profile
        pendingTraffic = nil
        bytesSent = 0
        bytesReceived = 0
        activeConnections = 0
        recordEvent(category: .control, eventName: "connect_start", reasonCode: "user_connect", detail: "\(profile.proxyMode.rawValue) \(profile.hostname):\(profile.port)")
        appendLog("Starting \(profile.proxyMode.rawValue) for \(profile.username)@\(profile.hostname):\(profile.port) (build \(BuildInfo.commit))")

        if let problem = JumpHost.validationError(profile) {
            appendLog("[ssh] \(profile.name): \(problem)")
            disconnectSync(nextState: .error(problem))
            return
        }
        let direct = directOpenSshCandidate(for: profile)
        if direct == nil, profile.hasJumpHost {
            // The built-in client cannot go through a jump host: it would connect to the VPS
            // directly, past the jump host, without saying so.
            let reason = "\(profile.name) connects through a jump host, which needs OpenSSH and a key, an agent or a saved password"
            appendLog("[ssh] \(reason)")
            disconnectSync(nextState: .error(reason))
            return
        }
        let previousStop = !isHoldingTunnel && !TunnelHelperClient.pendingStops.isIdle
        if direct == nil, !isHoldingTunnel, !previousStop {
            startLibsshSetup(profile: profile)
            return
        }
        Task { @MainActor in
            if previousStop {
                guard await self.waitForPreviousTunnelStop(attemptId: attemptId) else { return }
            }
            if self.isHoldingTunnel {
                guard await self.pointHeldTunnel(at: profile, attemptId: attemptId) else { return }
            }
            if let direct {
                await self.connectDirectOpenSsh(profile: profile, candidate: direct, attemptId: attemptId)
            } else {
                self.startLibsshSetup(profile: profile)
            }
        }
    }

    nonisolated static let previousTunnelStopWaitSeconds: TimeInterval = 8

    /// Waits until the helper has removed the previous run: a connect right after a disconnect,
    /// such as `swiftsshvpnctl connect` to another VPS, otherwise sends its first ssh connection
    /// into the old tunnel. False when this attempt was cancelled meanwhile.
    private func waitForPreviousTunnelStop(attemptId: UUID) async -> Bool {
        let started = Date()
        let done = await TunnelHelperClient.pendingStops.waitUntilIdle(timeout: Self.previousTunnelStopWaitSeconds)
        guard connectionAttemptId == attemptId, state.isBusy else { return false }
        let waited = Int(Date().timeIntervalSince(started) * 1000)
        if done {
            appendLog("[VPN] Waited \(waited) ms for the previous tunnel to be removed")
        } else {
            appendLog("[VPN] The previous tunnel is still being removed after \(Int(Self.previousTunnelStopWaitSeconds)) s; connecting anyway")
        }
        return true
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
        /// `-J` or a `ProxyCommand` for the jump host, from `JumpHost`; empty without one.
        let jumpArguments: [String]
        /// Jump host names the password helper must not answer.
        let askpassDenyHosts: [String]
        let identityAgent: String
        let keepalive: SshKeepaliveSettings
        /// Connect here instead of looking up `hostname`.
        let dialAddress: String?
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
        let hasJump = profile.hasJumpHost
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

        // A jump host's key can be read directly, so it is shown for approval like a VPS's.
        var hopChecking: HostKeyChecking = .strict
        if let jump = JumpHost.structured(profile),
           !SshKeyDiscovery.isHostKnown(hostname: jump.host, port: jump.port,
                                        knownHostsFiles: [store.knownHostsPath, SshKeyDiscovery.userKnownHostsPath]) {
            if heldDialAddress != nil {
                appendLog("[ssh] WARNING: the jump host \(jump.host) is not in known_hosts and names cannot be looked up while traffic is held; OpenSSH will record its key on first use")
                hopChecking = .acceptNew
            } else {
                state = .connecting("Verifying host key for the jump host \(jump.host)...")
                guard let approved = await approveScannedHostKey(hostname: jump.host, port: jump.port) else {
                    guard connectionAttemptId == attemptId else { return }
                    disconnectSync(nextState: .error("Host key for the jump host \(jump.host) was not approved"))
                    return
                }
                guard connectionAttemptId == attemptId else { return }
                hopChecking = approved
            }
        }

        state = .connecting("Starting OpenSSH tunnel pool...")
        // ssh's TCP connection goes to the first hop: the jump host when there is one. Full VPN
        // keeps that address outside the tunnel and the kill switch lets ssh reach it. A VPS
        // behind a jump host is never looked up here; only the jump host can.
        let firstHop = JumpHost.firstHop(of: profile)
        let resolvedIP: String?
        if let heldDialAddress {
            resolvedIP = heldDialAddress
        } else {
            resolvedIP = await resolveRemoteIP(hostname: firstHop.host)
        }
        guard connectionAttemptId == attemptId else { return }
        let remoteIP = resolvedIP ?? firstHop.host
        let isIPv4 = Self.isIPv4Address(remoteIP)
        let knownHostsFiles = [store.knownHostsPath, SshKeyDiscovery.userKnownHostsPath]
        let hop = JumpHost.HopSettings(
            hostKeyChecking: hopChecking,
            dialAddress: profile.hasJumpHost ? dialAddressOverride(for: profile) : nil,
            mayUseAskpass: Self.jumpMayUseAskpass(profile: profile, vpsKeyPath: candidate.keyPath, secret: candidate.secret),
            identityAgent: profile.identityAgent
        )
        let jumpArguments = JumpHost.sshArguments(for: profile, hop: hop, knownHostsFiles: knownHostsFiles, keepalive: profile.sshKeepalive)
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
            jumpArguments: jumpArguments,
            askpassDenyHosts: Self.askpassDenyHosts(for: profile),
            identityAgent: profile.identityAgent.trimmingCharacters(in: .whitespacesAndNewlines),
            keepalive: profile.sshKeepalive,
            dialAddress: profile.hasJumpHost ? nil : dialAddressOverride(for: profile)
        )

        do {
            let procs = try await launchOpenSshPool(config: cfg, attemptId: attemptId)
            guard connectionAttemptId == attemptId else {
                procs.forEach { $0.stop() }
                return
            }
            self.activeOpenSshConfig = cfg
            guard let installed = self.installSupervisorPool(procs, attemptId: attemptId) else {
                procs.forEach { $0.stop() }
                throw NSError(
                    domain: "VPNManager",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "All launched OpenSSH workers exited before tunnel activation"]
                )
            }
            guard let pool = self.openSshPool else { return }
            appendLog("[ssh] OpenSSH direct pool ready (\(installed.accepted.count) multiplexed connections)")
            let transport = TunnelTransport.openSsh(pool: pool) { [weak self] line in
                Task { @MainActor in self?.appendLog(line) }
            }
            await finishTunnelBringUp(transport: transport, profile: profile, remoteIP: remoteIP, attemptId: attemptId)
            reconcileDeadPoolWorkers()
            ensurePoolCapacity(config: cfg, attemptId: attemptId)
        } catch {
            guard connectionAttemptId == attemptId else { return }
            if profile.hasJumpHost {
                // No fallback: the built-in client would connect to the VPS past the jump host.
                let reason = "Could not connect through the jump host \(JumpHost.firstHop(of: profile).host): \(error.localizedDescription)"
                appendLog("[ssh] \(reason)")
                if continueFailover(afterFailure: reason, isLocal: false) { return }
                disconnectSync(nextState: .error(reason))
                return
            }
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
            keyPassphrase: store.passphrase(for: profile),
            dialAddress: dialAddressOverride(for: profile)
        )
        activeLibsshConfig = config
        sshSession = SocketSession(config: config, knownHostsPath: store.knownHostsPath, delegate: self)
    }

    /// Reconnect backoff ladder shared by the OpenSSH pool and the CSSH fallback, in seconds.
    nonisolated static func reconnectDelaySeconds(attempt: Int, maxDelaySeconds: Int = 12) -> UInt64 {
        let clampedCeiling = UInt64(max(4, min(60, maxDelaySeconds)))
        let ladder: [UInt64] = [1, 2, 4, 8, 12, 20, 30, 45, 60]
        let delay = ladder[min(max(attempt, 0), ladder.count - 1)]
        return min(delay, clampedCeiling)
    }

    /// While reconnect attempts keep failing because of this Mac's own network (no source
    /// address yet, no uplink), the reconnect loop retries this often instead of backing off.
    /// Those attempts fail at once and cost nothing on the server. Round 7: when a switch
    /// dropped the interface, the ladder spaced the attempts at 1, 2, 4 and 8 s and the
    /// tunnel came back 20 to 28 s after the switch, although the network had settled
    /// within a few seconds.
    nonisolated static let localFaultRetrySeconds: UInt64 = 2
    /// How long a run of local failures keeps the fast cadence. A Mac that stays offline
    /// goes back to the ladder after this.
    nonisolated static let localFaultFastRetryWindow: TimeInterval = 20

    /// The wait before the next reconnect attempt: the ladder, shortened to
    /// `localFaultRetrySeconds` while the failures since `localFaultsSince` have all been local.
    nonisolated static func reconnectWaitSeconds(
        attempt: Int,
        maxDelaySeconds: Int = 12,
        localFaultsSince: Date?,
        now: Date
    ) -> UInt64 {
        let ladder = reconnectDelaySeconds(attempt: attempt, maxDelaySeconds: maxDelaySeconds)
        guard let localFaultsSince,
              now.timeIntervalSince(localFaultsSince) < localFaultFastRetryWindow else { return ladder }
        return min(ladder, localFaultRetrySeconds)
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

    nonisolated private static func isIPv4Address(_ value: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, value, &addr) == 1
    }

    nonisolated private static func isIPv6Address(_ value: String) -> Bool {
        var addr = in6_addr()
        return inet_pton(AF_INET6, value, &addr) == 1
    }

    func disconnect() {
        appendLog("Disconnecting...")
        disconnectSync(nextState: .disconnected)
    }

    /// - Parameter holdTunnel: keep the helper's run (utun, routes, DNS and PF rules) for the
    ///   VPS a failover tries next. Everything else is torn down as usual.
    func disconnectSync(nextState: VPNState = .disconnected, holdTunnel: Bool = false) {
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

        recordEvent(
            category: .control,
            eventName: "disconnect",
            reasonCode: nextState == .disconnected ? "manual_disconnect" : "disconnect",
            detail: nextState.statusText
        )
        if case .error = nextState {
            endRecoveryEpisode("failed")
        } else {
            endRecoveryEpisode("stopped")
        }

        connectionAttemptId = UUID()
        isReconnecting = false
        consecutiveAllQuarantinedTicks = 0
        isProbingPoolLiveness = false
        poolEscalationBudget.reset()
        helperRepairBudget.reset()
        lastRouteRefreshRequestAt = nil
        isRepairingHelper = false
        isRefreshingPool = false
        if case .error(let message) = nextState {
            supervisor.markFailed(message)
        } else {
            supervisor.resetToIdle()
        }
        debouncedRefreshTask?.cancel()
        debouncedRefreshTask = nil
        pathDebouncer.reset()
        reconnectTask?.cancel()
        reconnectTask = nil
        failoverRetryTask?.cancel()
        failoverRetryTask = nil
        failoverFailures = nil
        cancelPendingPrompts(reason: nextState.statusText)
        // Release any CSSH reconnect attempt still parked on its connect outcome, and make sure
        // its delegate callbacks can no longer be mistaken for the live session.
        libsshReconnectAwaiter?.finishFailure(reason: nextState.statusText)
        libsshReconnectAwaiter = nil
        if let pending = libsshReconnectSession {
            libsshReconnectSession = nil
            pending.shutdown()
        }
        activeLibsshConfig = nil
        libsshSessionBox = nil
        trafficBaseTx = 0
        trafficBaseRx = 0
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

        heldDialAddress = nil
        if holdTunnel, tunnelHelper != nil {
            if !isHoldingTunnel { tunnelHeldSince = Date() }
            isHoldingTunnel = true
            if heldPathMonitor == nil { watchNetworkWhileHolding() }
        } else {
            dropTunnel()
        }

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
        isTestingWebsites = false
        websiteCheckResults.removeAll()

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

    func cancelPendingPrompts(reason: String) {
        if hostKeyPrompt != nil || secretPrompt != nil {
            recordEvent(category: .control, eventName: "prompt_cancelled", reasonCode: "prompt_cancelled", detail: reason)
        }
        resolveHostKeyPrompt(accepted: false)
        resolveSecretPrompt(value: nil)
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
        let capturedAttempt = await MainActor.run { () -> UUID in
            NSApp.activate(ignoringOtherApps: true)
            return self.connectionAttemptId
        }
        return await withCheckedContinuation { cont in
            Task { @MainActor in
                guard self.connectionAttemptId == capturedAttempt else {
                    self.recordStaleCallback("host_key_prompt", detail: "attempt=\(Self.shortId(capturedAttempt)) host=\(hostname)")
                    cont.resume(returning: false)
                    return
                }
                // Never overwrite an active prompt without resolving its continuation first.
                if self.hostKeyPrompt != nil {
                    self.resolveHostKeyPrompt(accepted: false)
                }
                self.hostKeyPrompt = HostKeyPrompt(
                    attemptId: capturedAttempt,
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
        let capturedAttempt = await MainActor.run { () -> UUID in
            NSApp.activate(ignoringOtherApps: true)
            return self.connectionAttemptId
        }
        return await withCheckedContinuation { cont in
            Task { @MainActor in
                guard self.connectionAttemptId == capturedAttempt else {
                    self.recordStaleCallback("secret_prompt", detail: "attempt=\(Self.shortId(capturedAttempt))")
                    cont.resume(returning: nil)
                    return
                }
                if self.isReconnecting {
                    self.state = .reconnecting("Waiting for user credentials (\(title))...")
                    self.appendLog("[CSSH] Reconnect paused awaiting user input: \(title)")
                }
                // Never overwrite an active prompt without resolving its continuation first.
                if self.secretPrompt != nil {
                    self.resolveSecretPrompt(value: nil)
                }
                self.secretPrompt = SecretPrompt(
                    attemptId: capturedAttempt,
                    title: title,
                    message: message,
                    continuation: cont
                )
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
                self.libsshReconnectAwaiter?.finishFailure(reason: reason)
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
            if self.continueFailover(afterFailure: reason) { return }
            self.disconnectSync(nextState: .error(reason))
        }
    }

    nonisolated func sessionLog(_ message: String) {
        Task { @MainActor in
            self.appendLog(message)
        }
    }

    // MARK: - Proxy + utun bring-up

    @discardableResult
    private func installSupervisorPool(
        _ candidates: [OpenSshTunnelProcess],
        attemptId: UUID
    ) -> (accepted: [OpenSshTunnelProcess], retired: [OpenSshTunnelProcess])? {
        guard let swapped = supervisor.installReplacementPool(newHandles: candidates, attemptId: attemptId) else {
            return nil
        }
        let accepted = swapped.accepted.compactMap { $0 as? OpenSshTunnelProcess }
        let retired = swapped.retired.compactMap { $0 as? OpenSshTunnelProcess }
        guard !accepted.isEmpty else { return nil }
        openSshProcesses = accepted
        if let pool = openSshPool {
            pool.replaceAll(ports: accepted.map(\.socksPort))
        } else {
            openSshPool = OpenSshPortPool(ports: accepted.map(\.socksPort))
        }
        return (accepted, retired)
    }

    private func launchSingleOpenSshWorker(
        config: ActiveOpenSshConfig,
        knownHosts: [String],
        isPrimary: Bool,
        attemptId: UUID,
        expectedEpoch: UInt64? = nil
    ) async throws -> OpenSshTunnelProcess {
        let proc = try OpenSshTunnelProcess()
        let boundEpoch = expectedEpoch ?? supervisor.poolEpoch
        supervisor.registerLaunchingWorker(handle: proc, attemptId: attemptId, epoch: boundEpoch, isPrimary: isPrimary)
        proc.onLog = { [weak self] line in
            if isPrimary || line.localizedCaseInsensitiveContains("error") || line.localizedCaseInsensitiveContains("failed") {
                Task { @MainActor in self?.appendLog(line) }
            }
        }
        proc.onUnexpectedExit = { [weak self, weak proc] code in
            Task { @MainActor in
                guard let self, let proc else { return }
                self.handleUnexpectedWorkerExit(
                    proc: proc,
                    code: code,
                    attemptId: attemptId,
                    expectedEpoch: expectedEpoch != nil ? boundEpoch : nil
                )
            }
        }
        do {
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
                jumpArguments: config.jumpArguments,
                askpassDenyHosts: config.askpassDenyHosts,
                identityAgent: config.identityAgent,
                keepalive: config.keepalive,
                dialAddress: config.dialAddress
            )
            guard supervisor.markWorkerReady(workerId: proc.workerId, attemptId: attemptId, epoch: boundEpoch) else {
                _ = supervisor.handleWorkerExit(
                    workerId: proc.workerId,
                    attemptId: attemptId,
                    epoch: boundEpoch,
                    port: proc.socksPort,
                    code: -1
                )
                proc.stop()
                throw CancellationError()
            }
            return proc
        } catch {
            _ = supervisor.handleWorkerExit(
                workerId: proc.workerId,
                attemptId: attemptId,
                epoch: boundEpoch,
                port: proc.socksPort,
                code: -1
            )
            proc.stop()
            throw error
        }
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
                    if idx > 0 {
                        // Stagger secondary SSH dials slightly so servers with strict
                        // MaxStartups / SYN limits do not reset concurrent handshakes.
                        try? await Task.sleep(nanoseconds: UInt64(idx) * 200_000_000)
                    }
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

    private func handleUnexpectedWorkerExit(proc: OpenSshTunnelProcess, code: Int32, attemptId: UUID, expectedEpoch: UInt64? = nil) {
        // Let the supervisor validate ownership by (attemptId, epoch, workerId, port) first so exits
        // during worker bring-up are captured even before the pool array is published.
        guard connectionAttemptId == attemptId,
              (expectedEpoch == nil || expectedEpoch == poolEpoch),
              supervisor.handleWorkerExit(
                  workerId: proc.workerId,
                  attemptId: attemptId,
                  epoch: expectedEpoch ?? supervisor.poolEpoch,
                  port: proc.socksPort,
                  code: code
              ) != nil else {
            recordStaleCallback(
                "worker_exit",
                detail: "worker=\(Self.shortId(proc.workerId)) port=:\(proc.socksPort) code=\(code) attempt=\(Self.shortId(attemptId)) epoch=\(expectedEpoch.map(String.init) ?? "any") current_attempt=\(Self.shortId(connectionAttemptId)) current_epoch=\(poolEpoch)",
                workerId: proc.workerId,
                workerPort: proc.socksPort
            )
            return
        }
        let wasInstalledInPool = openSshProcesses.contains { $0 === proc }
        openSshProcesses.removeAll { $0 === proc }
        openSshPool?.remove(port: proc.socksPort)
        let remaining = openSshPool?.count ?? 0
        let stderrReason = OpenSshErrorClassifier.classify(stderr: proc.lastErrorLine ?? "")
        recordEvent(
            category: .openSshProcess,
            eventName: "worker_exit",
            reasonCode: stderrReason,
            detail: "port=:\(proc.socksPort) code=\(code) remaining=\(remaining)\(wasInstalledInPool ? "" : " launching")",
            workerId: proc.workerId,
            workerPort: proc.socksPort
        )

        guard wasInstalledInPool, state.isConnected || isReconnecting else { return }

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
        _ = supervisor.reconcileDeadWorkers()
        let dead = openSshProcesses.filter { !$0.isRunning }
        guard !dead.isEmpty else { return }
        for proc in dead {
            openSshProcesses.removeAll { $0 === proc }
            openSshPool?.remove(port: proc.socksPort)
        }
    }

    private func setProxyKillSwitchBlocking(_ blocking: Bool) {
        socksServer?.setKillSwitchBlocking(blocking, closeActiveFlows: true)
        httpProxyServer?.setKillSwitchBlocking(blocking, closeActiveFlows: true)
        for forwarder in portForwarders.values {
            forwarder.setKillSwitchBlocking(blocking, closeActiveFlows: true)
        }
        if blocking,
           activeProfile?.systemKillSwitch == true,
           let profile = activeProfile,
           let helper = tunnelHelper,
           let remoteIP = activeRemoteIP {
            let bypass = SplitTunnelCIDR.effectiveBypassCIDRs(
                bypassLAN: profile.bypassLAN,
                bypassChinaIPs: profile.bypassChinaIPs,
                customBypassCIDRs: profile.customBypassCIDRs
            )
            // Early re-assertion only; reconnect loops wait for a confirmed result through
            // `confirmSystemKillSwitchForRecovery()` before handing traffic to a new transport.
            Task { @MainActor in
                if let err = await helper.setSystemKillSwitch(block: true, vpsIP: remoteIP, sshPort: JumpHost.firstHop(of: profile).port, bypassCidrs: bypass) {
                    self.appendLog("[VPN] Failed to enforce system kill switch: \(err)")
                    self.recordEvent(
                        category: .helper,
                        eventName: "system_kill_switch_unconfirmed",
                        reasonCode: "pf_enable_failed",
                        detail: err
                    )
                }
            }
        }
    }

    /// When the profile requires the system kill switch, re-applies it through the helper and
    /// waits for the result. Returns why protection could not be confirmed, or nil when it is
    /// confirmed or not required. Recovery must not hand traffic to a new transport until this
    /// returns nil.
    private func confirmSystemKillSwitchForRecovery() async -> String? {
        guard let profile = activeProfile,
              profile.systemKillSwitch,
              profile.proxyMode == .fullVPN else { return nil }
        guard let helper = tunnelHelper, let remoteIP = activeRemoteIP else {
            return "the tunnel helper is not running"
        }
        let bypass = SplitTunnelCIDR.effectiveBypassCIDRs(
            bypassLAN: profile.bypassLAN,
            bypassChinaIPs: profile.bypassChinaIPs,
            customBypassCIDRs: profile.customBypassCIDRs
        )
        return await helper.setSystemKillSwitch(block: true, vpsIP: remoteIP, sshPort: JumpHost.firstHop(of: profile).port, bypassCidrs: bypass)
    }

    /// Records a failed kill-switch confirmation during recovery and keeps traffic blocked.
    private func noteUnconfirmedKillSwitch(_ reason: String, retryNumber: Int) {
        appendLog("[VPN] System kill switch not confirmed (\(reason)); keeping traffic blocked and retrying")
        recordEvent(
            category: .helper,
            eventName: "system_kill_switch_unconfirmed",
            reasonCode: "pf_enable_failed",
            detail: reason,
            retryNumber: retryNumber
        )
        state = .reconnecting("System kill switch not confirmed; retrying...")
    }

    private func canMaintainPool(attemptId: UUID) -> Bool {
        connectionAttemptId == attemptId && state.isConnected && !isReconnecting && !isRefreshingPool
    }

    /// Replaces every worker after a network change that may have silently broken their TCP paths.
    /// Existing workers keep serving until the fresh pool is up, so local listeners and utun stay intact;
    /// if the fresh pool cannot start, the existing workers are kept.
    ///
    /// - Parameter retry: how many earlier attempts of this refresh failed because the local
    ///   network was not ready; 0 for a refresh started by a network event.
    private func refreshOpenSshPool(config: ActiveOpenSshConfig, attemptId: UUID, reason: String, retry: Int = 0) {
        guard connectionAttemptId == attemptId, state.isConnected, !isReconnecting, !isRefreshingPool,
              openSshPool != nil else { return }
        isRefreshingPool = true
        poolRefreshSerial &+= 1
        let refreshSerial = poolRefreshSerial
        // A refresh continuing an open pool-refresh episode (a retry, or a refresh started
        // while one was kept open) ends it, so the episode covers the whole outage.
        let ownsEpisode = beginRecoveryEpisode("pool_refresh", reason: reason) || recoveryEpisodeKind == "pool_refresh"
        supervisor.markRefreshing()
        if retry == 0 {
            appendLog("[ssh] \(reason); starting fresh workers before retiring existing ones")
            recordInterruptionLog(event: "pool_refresh", reason: reason)
        } else {
            appendLog("[ssh] retrying fresh workers (attempt \(retry + 1)) after the network settles")
        }
        recordEvent(category: .pool, eventName: "pool_refresh_started", reasonCode: reason, retryNumber: retry)
        let refreshStartedAt = Date()
        Task { @MainActor [weak self] in
            guard let self else { return }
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
                    self.supervisor.markConnected()
                    let fault = self.localFault(forFailure: error.localizedDescription, attemptStartedAt: refreshStartedAt)
                    let retryDelay = Self.freshWorkerRetryDelay(fault: fault, retry: retry)
                    if let retryDelay, let fault {
                        self.appendLog("[ssh] fresh workers failed (\(error.localizedDescription)); keeping existing workers, retrying in \(Int(retryDelay)) s (\(fault.logDescription))")
                        self.recordEvent(
                            category: .pool,
                            eventName: "pool_refresh_retry_scheduled",
                            reasonCode: fault.rawValue,
                            detail: error.localizedDescription,
                            retryNumber: retry + 1
                        )
                    } else {
                        self.appendLog("[ssh] fresh workers failed (\(error.localizedDescription)); keeping existing workers")
                        if ownsEpisode { self.endRecoveryEpisode("kept_existing_workers") }
                    }
                    self.ensurePoolCapacity(config: config, attemptId: attemptId)
                    if let fault, fault.asksForRouteRebuild {
                        await self.requestHelperRouteRefreshIfDue(fault: fault, reason: "fresh SSH workers: \(fault.logDescription)")
                    }
                    var retryAfter = retryDelay
                    if Self.shouldProbeExistingWorkers(afterFreshFailure: error.localizedDescription),
                       let pool = self.openSshPool {
                        // The network answered, but the VPS did not: the existing workers'
                        // paths are likely gone too. Test them now rather than after the
                        // retries (round 21b: 38 s), and reconnect at once if they are dead.
                        // Probing before the retry starts keeps the result current.
                        let probeStarted = Date()
                        self.appendLog("[ssh] the VPS did not answer fresh workers; testing the existing workers now")
                        if let verdict = await self.runPoolLivenessProbe(pool: pool, attemptId: attemptId) {
                            self.actOnPoolLivenessVerdict(
                                verdict,
                                config: config,
                                attemptId: attemptId,
                                deadReason: "existing workers failed their liveness probes after fresh workers could not reach the VPS",
                                excusedTimeoutAt: probeStarted
                            )
                            if verdict == .dead { return }
                        }
                        if let delay = retryAfter {
                            retryAfter = max(0, delay - Date().timeIntervalSince(probeStarted))
                        }
                    }
                    if let retryAfter {
                        self.scheduleFreshWorkerRetry(
                            config: config,
                            attemptId: attemptId,
                            reason: reason,
                            retry: retry + 1,
                            delay: retryAfter,
                            afterRefresh: refreshSerial
                        )
                    }
                }
                return
            }
            guard self.connectionAttemptId == attemptId, self.state.isConnected, !self.isReconnecting else {
                fresh.forEach { $0.stop() }
                // A reconnect loop that took over continues the same episode.
                if ownsEpisode, self.connectionAttemptId == attemptId, !self.isReconnecting {
                    self.endRecoveryEpisode("abandoned")
                }
                return
            }
            self.isRefreshingPool = false
            self.consecutiveAllQuarantinedTicks = 0
            let previousWorkers = self.openSshProcesses
            guard let installed = self.installSupervisorPool(fresh, attemptId: attemptId) else {
                fresh.forEach { $0.stop() }
                self.supervisor.markConnected()
                self.appendLog("[ssh] refreshed workers died before activation; keeping existing workers")
                if ownsEpisode { self.endRecoveryEpisode("kept_existing_workers") }
                self.ensurePoolCapacity(config: config, attemptId: attemptId)
                return
            }
            let acceptedIds = Set(installed.accepted.map(\.workerId))
            let retired = (previousWorkers + installed.retired).filter { !acceptedIds.contains($0.workerId) }
            var seenRetired = Set<UUID>()
            let uniqueRetired = retired.filter { seenRetired.insert($0.workerId).inserted }
            self.supervisor.markConnected()
            let graceSeconds: TimeInterval = reason.contains("sleep") ? 1.5 : 0.4
            // Drain by the retiring workers' own flow leases, not the manager-wide count, so
            // they close as soon as their own streams finish even while new traffic flows.
            let retiredPorts = uniqueRetired.map(\.socksPort)
            let pool = self.openSshPool
            let drainStarted = Date()
            self.supervisor.retireWorkers(
                uniqueRetired,
                activeFlowCount: { pool?.activeFlowCount(onPorts: retiredPorts) ?? 0 },
                graceSeconds: graceSeconds,
                maxDrainSeconds: Self.retiredWorkerMaxDrainSeconds,
                stillCarryingTraffic: {
                    pool?.hasRecentActivity(onPorts: retiredPorts, withinSeconds: Self.retiredWorkerActivityWindowSeconds) ?? false
                }
            ) { [weak self] remaining in
                guard let self else { return }
                let seconds = Date().timeIntervalSince(drainStarted)
                if remaining > 0 {
                    self.metricsCollector.addFlowsClosedOnRefresh(UInt64(remaining))
                }
                if seconds > graceSeconds + 0.5 {
                    self.appendLog(String(format: "[ssh] retired workers drained for %.1f s while their flows still received data (%d flow(s) left)", seconds, remaining))
                }
                self.recordEvent(category: .pool, eventName: "pool_retired_drained", reasonCode: reason, detail: String(format: "seconds=%.1f remaining=%d", seconds, remaining))
            }
            self.recordEvent(category: .pool, eventName: "pool_refresh_swapped", reasonCode: reason, detail: "fresh=\(installed.accepted.count) retired=\(uniqueRetired.count)")
            if ownsEpisode { self.endRecoveryEpisode("refreshed") }
            self.appendLog("[ssh] network refresh complete (\(installed.accepted.count) fresh workers, \(uniqueRetired.count) retired; existing streams may reconnect)")
            self.ensurePoolCapacity(config: config, attemptId: attemptId)
        }
    }

    /// Delays before retrying fresh workers that failed because the local network was not
    /// ready. Round 6 on the Mac: after a switch, fresh workers failed with "Can't assign
    /// requested address" for a few seconds, nothing retried them, and traffic waited about
    /// 10 s more for the liveness probes to escalate, about 20 s per switch. Every UDP flow
    /// started in that time held one of hev's slots, which filled the table once. The
    /// retries end before the liveness probes would escalate anyway.
    nonisolated static let freshWorkerRetryDelays: [TimeInterval] = [2, 3, 4]

    /// The longest a retired worker is kept for flows that still receive data after a pool
    /// refresh (plan N7). Before Sprint 10 every retired worker was closed after 0.4 s (1.5 s
    /// after sleep), cutting downloads that were working, as when a refresh follows a failed
    /// probe while the old path still carries traffic. A worker whose path died receives nothing
    /// and is still closed after the grace.
    nonisolated static let retiredWorkerMaxDrainSeconds: TimeInterval = 15

    /// A retired worker counts as still carrying traffic if one of its flows received bytes
    /// this recently. Each flow reports at most twice a second.
    nonisolated static let retiredWorkerActivityWindowSeconds: TimeInterval = 1.0

    /// Whether a failed refresh should test the existing workers at once: when fresh workers
    /// timed out reaching the VPS. A failure that is itself a local fault (no source address,
    /// no route) comes within a second of a network change while the network settles, and says
    /// nothing yet about the VPS; a timeout comes after the network carried the attempt.
    nonisolated static func shouldProbeExistingWorkers(afterFreshFailure message: String) -> Bool {
        isTimeoutFailure(message)
    }

    /// The delay before retry number `retry + 1`, or nil when the failure is not a local
    /// network fault or the retries are used up.
    nonisolated static func freshWorkerRetryDelay(fault: LocalNetworkFault?, retry: Int) -> TimeInterval? {
        guard fault != nil, retry >= 0, retry < freshWorkerRetryDelays.count else { return nil }
        return freshWorkerRetryDelays[retry]
    }

    private func scheduleFreshWorkerRetry(
        config: ActiveOpenSshConfig,
        attemptId: UUID,
        reason: String,
        retry: Int,
        delay: TimeInterval,
        afterRefresh serial: UInt64
    ) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            // A newer refresh (another network event) owns the episode and its own retries.
            guard let self, self.connectionAttemptId == attemptId, self.poolRefreshSerial == serial else { return }
            if self.canMaintainPool(attemptId: attemptId), self.openSshPool != nil {
                self.refreshOpenSshPool(config: config, attemptId: attemptId, reason: reason, retry: retry)
            } else if !self.isReconnecting, !self.isRefreshingPool, self.recoveryEpisodeKind == "pool_refresh" {
                // Neither a reconnect nor another refresh took the episode over.
                self.endRecoveryEpisode("abandoned")
            }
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

    nonisolated static func shouldEscalateStalledPool(
        respawnAttempts: Int,
        allWorkersQuarantined: Bool,
        autoReconnect: Bool
    ) -> Bool {
        respawnAttempts >= 2 && allWorkersQuarantined && autoReconnect
    }

    private func escalateStalledOpenSshPoolToReconnect(
        config: ActiveOpenSshConfig,
        attemptId: UUID,
        reason: String,
        excusedTimeoutAt: Date? = nil
    ) {
        guard canMaintainPool(attemptId: attemptId), activeProfile?.autoReconnect == true else { return }
        beginRecoveryEpisode("pool_escalation", reason: reason)
        consecutiveAllQuarantinedTicks = 0
        let zombies = openSshProcesses
        openSshProcesses = []
        openSshPool?.replaceAll(ports: [])
        zombies.forEach {
            _ = supervisor.handleWorkerExit(
                workerId: $0.workerId,
                attemptId: attemptId,
                epoch: supervisor.poolEpoch,
                port: $0.socksPort,
                code: -1
            )
            $0.stop()
        }
        appendLog("[ssh] \(reason); retiring \(zombies.count) unresponsive worker(s) and escalating to full reconnect")
        recordEvent(category: .pool, eventName: "zombie_pool_escalated", reasonCode: reason, detail: "retired=\(zombies.count)")
        startReconnectLoop(config: config, attemptId: attemptId, excusedTimeoutAt: excusedTimeoutAt)
    }

    /// Runs independent probes to multiple endpoints through the OpenSSH pool to confirm whether
    /// timeouts are caused by a dead SSH tunnel vs blocked destination traffic.
    private func verifyPoolLivenessAndEscalateIfDead(
        pool: OpenSshPortPool,
        config: ActiveOpenSshConfig,
        attemptId: UUID
    ) {
        Task { @MainActor [weak self] in
            guard let self,
                  let verdict = await self.runPoolLivenessProbe(pool: pool, attemptId: attemptId) else { return }
            self.actOnPoolLivenessVerdict(
                verdict,
                config: config,
                attemptId: attemptId,
                deadReason: "independent tunnel liveness probes failed across all workers"
            )
        }
    }

    /// Probes the pool and returns its verdict, or nil when no verdict applies: another probe
    /// is running, the pool cannot be maintained, the escalation budget is spent, or the pool
    /// changed while the probe waited.
    private func runPoolLivenessProbe(pool: OpenSshPortPool, attemptId: UUID) async -> PoolLivenessVerdict? {
        guard !isProbingPoolLiveness, canMaintainPool(attemptId: attemptId) else { return nil }
        guard poolEscalationBudget.canEscalate() else {
            consecutiveAllQuarantinedTicks = 0
            recordEvent(
                category: .pool,
                eventName: "pool_escalation_suppressed",
                reasonCode: "escalation_budget_exhausted"
            )
            return nil
        }
        isProbingPoolLiveness = true
        defer { isProbingPoolLiveness = false }
        // The probe's verdict applies only to the pool it measured. A refresh, reconnect or
        // disconnect while it awaits a result bumps the supervisor epoch (and re-registers
        // ports), and the stale result must then change nothing.
        let probeEpoch = poolEpoch
        // Both at once, so a dead pool is known after one timeout instead of two, and the
        // timeout can allow for a line that loses packets.
        let endpoints: [(String, Int)] = [("1.1.1.1", 443), ("8.8.8.8", 443)]
        var picks: [(host: String, port: Int, worker: PoolWorker)] = []
        for (host, port) in endpoints {
            guard let worker = pool.nextWorker() else { break }
            picks.append((host, port, worker))
        }
        let queue = probeQueue
        let timeout = Self.poolProbeTimeoutSeconds
        let outcomes = await withTaskGroup(of: (worker: PoolWorker, error: Error?).self) { group in
            for pick in picks {
                group.addTask {
                    do {
                        let (conn, _) = try await Socks5Dialer.openStream(
                            to: pick.host,
                            port: pick.port,
                            viaSocksPort: pick.worker.port,
                            queue: queue,
                            timeoutSeconds: timeout
                        )
                        conn.cancel()
                        return (pick.worker, nil)
                    } catch {
                        return (pick.worker, error)
                    }
                }
            }
            var all: [(worker: PoolWorker, error: Error?)] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        guard Self.isPoolProbeCurrent(
            capturedAttemptId: attemptId,
            capturedEpoch: probeEpoch,
            currentAttemptId: connectionAttemptId,
            currentEpoch: poolEpoch,
            canMaintain: canMaintainPool(attemptId: attemptId)
        ) else {
            recordStalePoolProbe()
            return nil
        }
        var probeSucceeded = false
        for outcome in outcomes {
            if let error = outcome.error {
                let kind = pool.recordDialFailure(on: outcome.worker.port, error: error, generation: outcome.worker.generation)
                // A SOCKS remote rejection from 1.1.1.1 / 8.8.8.8 still proves the SSH
                // worker is forwarding requests cleanly.
                if kind == .remoteRejection { probeSucceeded = true }
            } else {
                pool.recordDialSuccess(on: outcome.worker.port, generation: outcome.worker.generation)
                probeSucceeded = true
            }
        }
        let receivedRecently = pool.hasRecentActivity(
            onPorts: pool.allPorts,
            withinSeconds: Self.poolProbeActivityWindowSeconds
        )
        consecutiveAllQuarantinedTicks = 0
        return Self.poolLivenessVerdict(probeSucceeded: probeSucceeded, receivedRecently: receivedRecently)
    }

    /// Keeps a live or slow pool, and escalates a dead one to a full reconnect.
    ///
    /// - Parameter excusedTimeoutAt: when a fresh worker last timed out reaching the VPS since
    ///   the network changed; that timeout was the one a network change excuses, so the
    ///   reconnect does not excuse another (round 23b).
    private func actOnPoolLivenessVerdict(
        _ verdict: PoolLivenessVerdict,
        config: ActiveOpenSshConfig,
        attemptId: UUID,
        deadReason: String,
        excusedTimeoutAt: Date? = nil
    ) {
        switch verdict {
        case .alive:
            recordEvent(category: .pool, eventName: "pool_probe_passed", reasonCode: "tunnel_alive_dest_issue")
            appendLog("[ssh] Independent liveness probe passed; keeping live SSH pool")
        case .slow:
            recordEvent(category: .pool, eventName: "pool_probe_slow", reasonCode: "data_still_arriving")
            appendLog("[ssh] Liveness probes timed out, but data arrived from the VPS in the last \(Int(Self.poolProbeActivityWindowSeconds)) s; keeping the SSH pool on a slow network")
        case .dead:
            poolEscalationBudget.recordEscalation()
            recordEvent(category: .pool, eventName: "pool_probe_failed", reasonCode: "all_probes_failed")
            escalateStalledOpenSshPoolToReconnect(
                config: config,
                attemptId: attemptId,
                reason: deadReason,
                excusedTimeoutAt: excusedTimeoutAt
            )
        }
    }

    /// How long each liveness probe waits. 2.5 s, one after the other, gave up on pools that
    /// still worked when the line lost packets: a lost SYN alone is resent after 1 s.
    nonisolated static let poolProbeTimeoutSeconds: Double = 4

    /// A pool that received data from the VPS this recently is slow, not dead, whatever the
    /// probes say.
    nonisolated static let poolProbeActivityWindowSeconds: TimeInterval = 5

    enum PoolLivenessVerdict: Equatable {
        /// A probe got through.
        case alive
        /// No probe got through, but flows still receive data.
        case slow
        /// Nothing got through; reconnect.
        case dead
    }

    nonisolated static func poolLivenessVerdict(probeSucceeded: Bool, receivedRecently: Bool) -> PoolLivenessVerdict {
        if probeSucceeded { return .alive }
        return receivedRecently ? .slow : .dead
    }

    /// True when a liveness probe begun for (`capturedAttemptId`, `capturedEpoch`) may still
    /// update worker health or escalate: same connection attempt, same pool epoch, and the
    /// pool is still in a maintainable state.
    nonisolated static func isPoolProbeCurrent(
        capturedAttemptId: UUID,
        capturedEpoch: UInt64,
        currentAttemptId: UUID,
        currentEpoch: UInt64,
        canMaintain: Bool
    ) -> Bool {
        capturedAttemptId == currentAttemptId && capturedEpoch == currentEpoch && canMaintain
    }

    private func recordStalePoolProbe() {
        metricsCollector.incrementStaleCallbacksIgnored()
        recordEvent(category: .pool, eventName: "pool_probe_stale", reasonCode: "pool_replaced_during_probe")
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
        supervisor.incrementRespawnsInFlight()
        Task { @MainActor in
            defer {
                self.supervisor.decrementRespawnsInFlight(expectedAttemptId: attemptId, expectedEpoch: respawnEpoch)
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
                        attemptId: attemptId,
                        expectedEpoch: respawnEpoch
                    )
                    guard Self.shouldAcceptRespawnedWorker(
                        canMaintain: self.canMaintainPool(attemptId: attemptId),
                        expectedEpoch: respawnEpoch,
                        currentEpoch: self.poolEpoch,
                        activeCount: self.openSshPool?.count ?? 0,
                        targetCount: config.poolSize
                    ) else {
                        _ = self.supervisor.handleWorkerExit(
                            workerId: proc.workerId,
                            attemptId: attemptId,
                            epoch: respawnEpoch,
                            port: proc.socksPort,
                            code: 0
                        )
                        proc.stop()
                        return
                    }
                    // A worker that died after readiness was confirmed is never published; its
                    // exit callback (or the next respawn) handles the slot.
                    guard proc.isRunning else {
                        _ = self.supervisor.handleWorkerExit(
                            workerId: proc.workerId,
                            attemptId: attemptId,
                            epoch: respawnEpoch,
                            port: proc.socksPort,
                            code: -1
                        )
                        attempt += 1
                        continue
                    }
                    self.openSshProcesses.append(proc)
                    self.openSshPool?.add(port: proc.socksPort)
                    self.appendLog("[ssh] replacement worker ready on :\(proc.socksPort) (\(self.openSshPool?.count ?? 0)/\(config.poolSize) active)")
                    return
                } catch {
                    guard self.canMaintainPool(attemptId: attemptId) else { return }
                    attempt += 1
                    let allQuarantined = self.openSshPool?.areAllWorkersQuarantined() == true
                    if Self.shouldEscalateStalledPool(
                        respawnAttempts: attempt,
                        allWorkersQuarantined: allQuarantined,
                        autoReconnect: self.activeProfile?.autoReconnect == true
                    ) {
                        if self.poolEscalationBudget.canEscalate() {
                            self.poolEscalationBudget.recordEscalation()
                            self.appendLog("[ssh] worker respawn #\(attempt) failed (\(error.localizedDescription)) while remaining workers are quarantined")
                            self.escalateStalledOpenSshPoolToReconnect(
                                config: config,
                                attemptId: attemptId,
                                reason: "all remaining pool workers quarantined during failed respawns"
                            )
                            return
                        }
                        self.recordEvent(
                            category: .pool,
                            eventName: "pool_escalation_suppressed",
                            reasonCode: "respawn_escalation_budget_exhausted"
                        )
                    }
                    let next = Self.workerRespawnDelay(attempt: attempt, jitter: 0)
                    self.appendLog("[ssh] worker respawn attempt #\(attempt) failed: \(error.localizedDescription); retrying in ~\(Int(next.rounded()))s")
                }
            }
        }
    }

    /// - Parameter excusedTimeoutAt: a timeout reaching the VPS that the latest network change
    ///   already excused, so that the loop's first timeout counts toward failover.
    private func startReconnectLoop(config: ActiveOpenSshConfig, attemptId: UUID, excusedTimeoutAt: Date? = nil) {
        guard !isReconnecting else { return }
        isReconnecting = true
        beginRecoveryEpisode("openssh_reconnect", reason: "all OpenSSH workers exited")
        supervisor.markReconnecting()
        if activeProfile?.killSwitch == true {
            setProxyKillSwitchBlocking(true)
            appendLog("[VPN] Kill switch engaged while reconnecting SSH")
        }
        consecutiveAllQuarantinedTicks = 0
        state = .reconnecting("SSH tunnel lost, retrying...")
        recordInterruptionLog(event: "openssh_reconnect_start", reason: "all OpenSSH workers exited")
        metricsCollector.incrementReconnectAttempts()
        recordEvent(category: .pool, eventName: "reconnect_start", reasonCode: "all_workers_exited")

        let maxDelay = activeProfile?.reconnectMaxDelaySeconds ?? 12
        let failoverThreshold = activeProfile?.autoFailoverAfterAttempts ?? 3

        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor in
            var retryIdx = 0
            // Attempts that failed because of this Mac's own network (no usable source address
            // while an interface rejoins, no uplink, or a path that changed during the attempt)
            // say nothing about the server, so they do not count toward failing over to a
            // backup VPS.
            var serverAttributableFailures = 0
            var localFaultsSince: Date?
            // When the last timed-out attempt excused by a network change failed.
            var lastExcusedTimeoutAt: Date? = excusedTimeoutAt
            while !Task.isCancelled && self.connectionAttemptId == attemptId && self.isReconnecting {
                let waitSec = Self.reconnectWaitSeconds(
                    attempt: retryIdx,
                    maxDelaySeconds: maxDelay,
                    localFaultsSince: localFaultsSince,
                    now: Date()
                )
                retryIdx += 1
                self.state = .reconnecting("Attempt #\(retryIdx) in \(waitSec)s...")
                try? await Task.sleep(nanoseconds: waitSec * 1_000_000_000)
                guard !Task.isCancelled, self.connectionAttemptId == attemptId, self.isReconnecting else { return }

                if let pfError = await self.confirmSystemKillSwitchForRecovery() {
                    guard !Task.isCancelled, self.connectionAttemptId == attemptId, self.isReconnecting else { return }
                    self.noteUnconfirmedKillSwitch(pfError, retryNumber: retryIdx)
                    continue
                }
                guard !Task.isCancelled, self.connectionAttemptId == attemptId, self.isReconnecting else { return }

                self.state = .reconnecting("Connecting SSH workers (attempt #\(retryIdx))...")
                let attemptStartedAt = Date()
                do {
                    let procs = try await self.launchOpenSshPool(config: config, attemptId: attemptId)
                    guard !Task.isCancelled, self.connectionAttemptId == attemptId else {
                        procs.forEach { $0.stop() }
                        return
                    }
                    guard let installed = self.installSupervisorPool(procs, attemptId: attemptId) else {
                        procs.forEach { $0.stop() }
                        throw NSError(
                            domain: "VPNManager",
                            code: -2,
                            userInfo: [NSLocalizedDescriptionKey: "Reconnected OpenSSH workers exited before activation"]
                        )
                    }
                    self.supervisor.markConnected()
                    self.setProxyKillSwitchBlocking(false)
                    self.isReconnecting = false
                    self.metricsCollector.incrementSuccessfulRecoveries()
                    let socksPort = Int(self.socksServer?.port ?? UInt16(self.activeProfile?.socksPort ?? 1088))
                    let remoteIP = self.activeRemoteIP ?? config.hostname
                    self.state = .connected(utunName: self.activeUtunName, remoteIP: remoteIP, socksPort: socksPort)
                    self.recordEvent(category: .pool, eventName: "reconnect_succeeded", reasonCode: "recovered", retryNumber: retryIdx)
                    self.endRecoveryEpisode("recovered")
                    self.appendLog("[ssh] Auto-reconnected OpenSSH pool (\(installed.accepted.count) workers)")
                    self.ensurePoolCapacity(config: config, attemptId: attemptId)
                    return
                } catch {
                    self.appendLog("[ssh] Reconnect attempt #\(retryIdx) failed: \(error.localizedDescription)")
                    if let fault = self.excusedLocalFault(
                        forFailure: error.localizedDescription,
                        attemptStartedAt: attemptStartedAt,
                        lastExcusedTimeoutAt: &lastExcusedTimeoutAt
                    ) {
                        self.recordEvent(
                            category: .pool,
                            eventName: "reconnect_local_network_fault",
                            reasonCode: fault.rawValue,
                            detail: error.localizedDescription,
                            retryNumber: retryIdx
                        )
                        self.appendLog("[ssh] Local network not ready (\(fault.logDescription)); retrying without counting toward failover")
                        if localFaultsSince == nil { localFaultsSince = Date() }
                        if fault.asksForRouteRebuild {
                            await self.requestHelperRouteRefreshIfDue(fault: fault, reason: "SSH reconnect: \(fault.logDescription)")
                        }
                        continue
                    }
                    localFaultsSince = nil
                    serverAttributableFailures += 1
                    if serverAttributableFailures >= failoverThreshold,
                       self.store.autoFailover,
                       self.store.profiles.count > 1,
                       let nextProfile = self.nextFailoverProfile(after: self.activeProfile?.id) {
                        self.appendLog("[VPN] Auto-failing over to backup VPS: \(nextProfile.name) (\(nextProfile.hostname))")
                        self.failOver(to: nextProfile, failures: 0)
                        return
                    }
                }
            }
        }
    }

    nonisolated static func makeHelperRepairBudget() -> PoolEscalationBudget {
        PoolEscalationBudget(cooldownSeconds: 0, windowSeconds: 600, maxEscalationsInWindow: 3)
    }

    /// What the helper-only repair may do once it has asked the stopped run to block traffic.
    enum HelperRepairGate: Equatable {
        /// Protection is confirmed (or not required): replace the helper.
        case proceed
        /// The stopped run no longer owns protection, so asking it again cannot succeed. The
        /// replacement's start takes protection over before it does anything else, and fails
        /// if PF cannot be enabled.
        case protectedStart
        /// The repair no longer belongs to the live connection: touch nothing.
        case stale
    }

    /// Seconds between kill-switch confirmations while a repair waits for protection.
    nonisolated static func helperRepairRetryDelay(attempt: Int) -> Double {
        min(8, pow(2, Double(max(0, attempt - 1))))
    }

    /// Confirms the system kill switch before the helper-only repair stops the old run. A
    /// failure that may pass keeps the repair waiting, with traffic blocked, until protection
    /// is confirmed or the repair goes stale; it never goes ahead unprotected.
    static func gateHelperRepair(
        protectionRequired: Bool,
        confirm: () async -> KillSwitchConfirmation,
        isCurrent: () -> Bool,
        onUnconfirmed: (String, Int) -> Void,
        sleep: (Double) async -> Void
    ) async -> HelperRepairGate {
        guard isCurrent() else { return .stale }
        guard protectionRequired else { return .proceed }
        var attempt = 1
        while true {
            let outcome = await confirm()
            guard isCurrent() else { return .stale }
            switch outcome {
            case .confirmed:
                return .proceed
            case .notOwner:
                return .protectedStart
            case .failed(let reason):
                onUnconfirmed(reason, attempt)
                await sleep(helperRepairRetryDelay(attempt: attempt))
                guard isCurrent() else { return .stale }
                attempt += 1
            }
        }
    }

    /// Minimum spacing between route rebuild requests to the helper.
    /// 5 s lets the second fresh-worker retry after a switch ask again.
    nonisolated static let routeRefreshMinInterval: TimeInterval = 5

    nonisolated static func routeRefreshDue(lastRequestAt: Date?, now: Date) -> Bool {
        guard let lastRequestAt else { return true }
        return now.timeIntervalSince(lastRequestAt) >= routeRefreshMinInterval
    }

    /// Asks the helper to delete and re-add the VPS bypass route and the physical bindings, for
    /// the SSH failures in `LocalNetworkFault.asksForRouteRebuild`. Throttled, because a network
    /// that really has no address or no route yet fails the same way, and the helper waits for
    /// an address before it rebuilds anything.
    private func requestHelperRouteRefreshIfDue(fault: LocalNetworkFault, reason: String) async {
        guard let helper = tunnelHelper else { return }
        let now = Date()
        guard Self.routeRefreshDue(lastRequestAt: lastRouteRefreshRequestAt, now: now) else { return }
        lastRouteRefreshRequestAt = now
        await sendHelperRouteRefresh(helper, reasonCode: fault.rawValue, reason: reason)
    }

    private func sendHelperRouteRefresh(_ helper: TunnelHelperClient, reasonCode: String, reason: String) async {
        if let error = await helper.requestRouteRefresh() {
            appendLog("[helper] Route rebuild request failed: \(error)")
            recordEvent(category: .helper, eventName: "route_refresh_failed", reasonCode: "helper_error", detail: error)
        } else {
            appendLog("[helper] Asked the helper to rebuild bypass routes (\(reason))")
            recordEvent(category: .helper, eventName: "route_refresh_requested", reasonCode: reasonCode, detail: reason)
        }
    }

    /// Classifies connection errors caused by this Mac's own network state rather than the
    /// server; those never count toward failing over to a backup VPS.
    nonisolated static func localNetworkFault(_ message: String) -> LocalNetworkFault? {
        let lower = message.lowercased()
        if lower.contains("can't assign requested address")
            || lower.contains("can\u{2019}t assign requested address") {
            return .addressNotAvailable
        }
        if lower.contains("network is unreachable") || lower.contains("network is down") {
            return .networkUnreachable
        }
        return nil
    }

    nonisolated static func isLocalNetworkFault(_ message: String) -> Bool {
        localNetworkFault(message) != nil
    }

    /// How long after a path change a failed attempt is still put down to the network settling.
    nonisolated static let pathSettleSeconds: TimeInterval = 15

    /// Classifies a failed reconnect attempt from the Mac's network state, for failures whose
    /// message says nothing useful (ssh can exit with status 255 and no message in a dark wake).
    ///
    /// - Parameter path: the latest path snapshot, nil when none has been seen yet.
    /// - Parameter lastPathChangeAt: when the path last changed, nil when it has not.
    nonisolated static func localNetworkState(
        path: NetworkPathSnapshot?,
        lastPathChangeAt: Date?,
        attemptStartedAt: Date
    ) -> LocalNetworkFault? {
        if let path, !path.isUp || path.interfaces.isEmpty {
            return .noUplink
        }
        if let lastPathChangeAt,
           lastPathChangeAt >= attemptStartedAt.addingTimeInterval(-pathSettleSeconds) {
            return .networkChanging
        }
        return nil
    }

    /// The local fault that excuses a failed reconnect attempt from counting toward failover,
    /// or nil when it counts. Records when a timeout was excused, so that the next one is
    /// excused only after another network change.
    private func excusedLocalFault(
        forFailure message: String,
        attemptStartedAt: Date,
        lastExcusedTimeoutAt: inout Date?
    ) -> LocalNetworkFault? {
        guard let fault = localFault(forFailure: message, attemptStartedAt: attemptStartedAt) else { return nil }
        let timedOut = Self.isTimeoutFailure(message)
        guard Self.excusesFailedReconnect(
            fault: fault,
            timedOut: timedOut,
            pathChangeAt: lastPathChangeAt,
            lastExcusedTimeoutAt: lastExcusedTimeoutAt
        ) else {
            appendLog("[ssh] The VPS timed out again with no network change since; counting this attempt toward failover")
            return nil
        }
        if fault == .networkChanging, timedOut { lastExcusedTimeoutAt = Date() }
        return fault
    }

    /// Whether a failed reconnect attempt is put down to this Mac's network and so does not
    /// count toward failing over. Instant faults (no source address, no route, no uplink) always
    /// are. An attempt that timed out reaching the VPS while the network had just changed is
    /// excused only if the network changed again since the last timeout excused this way: one
    /// switch reports several path changes within seconds, and round 23 had three 8-second
    /// timeouts in a row excused because the path had changed within 15 s of their start, so
    /// failover came 85 s after the switch instead of about 45 s.
    nonisolated static func excusesFailedReconnect(
        fault: LocalNetworkFault,
        timedOut: Bool,
        pathChangeAt: Date?,
        lastExcusedTimeoutAt: Date?
    ) -> Bool {
        guard fault == .networkChanging, timedOut, let pathChangeAt else { return true }
        guard let lastExcusedTimeoutAt else { return true }
        return pathChangeAt > lastExcusedTimeoutAt
    }

    /// An ssh failure that came from waiting for the VPS, not from this Mac refusing at once.
    nonisolated static func isTimeoutFailure(_ message: String) -> Bool {
        let lower = message.lowercased()
        return (lower.contains("timed out") || lower.contains("timeout")) && localNetworkFault(message) == nil
    }

    /// The reason a failed reconnect attempt does not count toward failover, or nil when it does.
    private func localFault(forFailure message: String, attemptStartedAt: Date) -> LocalNetworkFault? {
        Self.localNetworkFault(message)
            ?? Self.localNetworkState(
                path: lastPathSnapshot,
                lastPathChangeAt: lastPathChangeAt,
                attemptStartedAt: attemptStartedAt
            )
    }

    nonisolated static func classifyLibsshFailure(reason: String) -> LibsshFailureClass {
        let lower = reason.lowercased()
        if lower.contains("host key")
            && (lower.contains("mismatch") || lower.contains("changed") || lower.contains("verification") || lower.contains("rejected") || lower.contains("not approved")) {
            return .hostKeyMismatch
        }
        if lower.contains("cancel") || lower.contains("declined") {
            return .userCancelled
        }
        if lower.contains("auth")
            || lower.contains("permission denied")
            || lower.contains("password")
            || lower.contains("passphrase")
            || lower.contains("publickey")
            || lower.contains("public key")
            || lower.contains("credential") {
            return .authenticationFailed
        }
        if lower.contains("timed out") || lower.contains("timeout") {
            return .timedOut
        }
        return .networkFailure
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
        beginRecoveryEpisode("cssh_reconnect", reason: "CSSH session lost")
        supervisor.markReconnecting()
        if activeProfile?.killSwitch == true {
            setProxyKillSwitchBlocking(true)
            appendLog("[VPN] Kill switch engaged while reconnecting the CSSH session")
        }
        state = .reconnecting("SSH session lost, retrying...")
        recordInterruptionLog(event: "cssh_reconnect_start", reason: "CSSH session lost")
        metricsCollector.incrementReconnectAttempts()
        recordEvent(category: .cssh, eventName: "cssh_reconnect_start", reasonCode: "cssh_session_lost")

        // The dead session cannot carry flows; drop it so nothing keeps dialing through it.
        if let dead = sshSession {
            sshSession = nil
            dead.shutdown()
        }

        let maxDelay = activeProfile?.reconnectMaxDelaySeconds ?? 12
        let failoverThreshold = activeProfile?.autoFailoverAfterAttempts ?? 3
        let authRetryLimit = (activeProfile?.authMode == .sshKey) ? 1 : 2

        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor in
            var attempt = 0
            var consecutiveAuthFailures = 0
            var serverAttributableFailures = 0
            var localFaultsSince: Date?
            // When the last timed-out attempt excused by a network change failed.
            var lastExcusedTimeoutAt: Date?
            while !Task.isCancelled && self.connectionAttemptId == attemptId && self.isReconnecting {
                let waitSec = Self.reconnectWaitSeconds(
                    attempt: attempt,
                    maxDelaySeconds: maxDelay,
                    localFaultsSince: localFaultsSince,
                    now: Date()
                )
                attempt += 1
                self.state = .reconnecting("Attempt #\(attempt) in \(waitSec)s...")
                try? await Task.sleep(nanoseconds: waitSec * 1_000_000_000)
                guard !Task.isCancelled, self.connectionAttemptId == attemptId, self.isReconnecting else { return }

                if let pfError = await self.confirmSystemKillSwitchForRecovery() {
                    guard !Task.isCancelled, self.connectionAttemptId == attemptId, self.isReconnecting else { return }
                    self.noteUnconfirmedKillSwitch(pfError, retryNumber: attempt)
                    continue
                }
                guard !Task.isCancelled, self.connectionAttemptId == attemptId, self.isReconnecting else { return }

                self.state = .reconnecting("Reconnecting SSH session (attempt #\(attempt))...")
                let attemptStartedAt = Date()
                let outcome = await self.attemptLibsshConnect(config: config, attemptId: attemptId)
                guard self.connectionAttemptId == attemptId, self.isReconnecting else {
                    if case .connected(let session, _) = outcome {
                        session.shutdown()
                    }
                    return
                }

                switch outcome {
                case .connected(let session, let remoteIP):
                    guard let profile = self.activeProfile else {
                        session.shutdown()
                        return
                    }
                    self.sshSession = session
                    self.metricsCollector.incrementSuccessfulRecoveries()
                    self.rebindLibsshTransport(
                        session: session,
                        remoteIP: remoteIP,
                        profile: profile,
                        attemptId: attemptId
                    )
                    return

                case .failed(let classification, let reason):
                    self.recordEvent(
                        category: .cssh,
                        eventName: "cssh_reconnect_attempt_failed",
                        reasonCode: classification.rawValue,
                        detail: reason,
                        retryNumber: attempt
                    )
                    switch classification {
                    case .hostKeyMismatch:
                        self.appendLog("[CSSH] Reconnect aborted: \(reason)")
                        self.disconnectSync(nextState: .error("Host key verification failed: \(reason)"))
                        return
                    case .userCancelled:
                        self.appendLog("[CSSH] Reconnect cancelled by user")
                        self.disconnectSync(nextState: .disconnected)
                        return
                    case .authenticationFailed:
                        consecutiveAuthFailures += 1
                        if consecutiveAuthFailures >= authRetryLimit {
                            if self.store.autoFailover,
                               self.store.profiles.count > 1,
                               let nextProfile = self.nextFailoverProfile(after: self.activeProfile?.id) {
                                self.appendLog("[VPN] CSSH auth failed (\(reason)); failing over to \(nextProfile.name)")
                                self.failOver(to: nextProfile, failures: 0)
                                return
                            }
                            self.appendLog("[CSSH] Reconnect stopped due to authentication failure: \(reason)")
                            self.disconnectSync(nextState: .error("SSH authentication failed: \(reason)"))
                            return
                        }
                    case .networkFailure, .timedOut:
                        consecutiveAuthFailures = 0
                    }

                    if let fault = self.excusedLocalFault(
                        forFailure: reason,
                        attemptStartedAt: attemptStartedAt,
                        lastExcusedTimeoutAt: &lastExcusedTimeoutAt
                    ) {
                        self.appendLog("[CSSH] Local network not ready (\(fault.logDescription)); retrying without counting toward failover")
                        if localFaultsSince == nil { localFaultsSince = Date() }
                        if fault.asksForRouteRebuild {
                            await self.requestHelperRouteRefreshIfDue(fault: fault, reason: "CSSH reconnect: \(fault.logDescription)")
                        }
                        continue
                    }
                    localFaultsSince = nil
                    serverAttributableFailures += 1
                    if serverAttributableFailures >= failoverThreshold,
                       self.store.autoFailover,
                       self.store.profiles.count > 1,
                       let nextProfile = self.nextFailoverProfile(after: self.activeProfile?.id) {
                        self.appendLog("[VPN] Auto-failing over to backup VPS: \(nextProfile.name) (\(nextProfile.hostname))")
                        self.failOver(to: nextProfile, failures: 0)
                        return
                    }
                }
            }
        }
    }

    /// Creates one replacement CSSH session and waits for it to authenticate, fail, or time out.
    private func attemptLibsshConnect(
        config: SshTargetConfig,
        attemptId: UUID
    ) async -> LibsshConnectOutcome {
        let awaiter = LibsshConnectAwaiter()
        // Assigned before any suspension point, so the delegate cannot report back first.
        let session = SocketSession(config: config, knownHostsPath: store.knownHostsPath, delegate: self)
        libsshReconnectAwaiter = awaiter
        libsshReconnectSession = session

        let timeout = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.libsshConnectTimeoutSeconds * 1_000_000_000)
            awaiter.finishFailure(reason: "CSSH reconnect timed out after \(Self.libsshConnectTimeoutSeconds)s")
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

        if let remoteIP, connectionAttemptId == attemptId, !session.isClosed {
            return .connected(session: session, remoteIP: remoteIP)
        }
        let reason = awaiter.failureReason
            ?? (remoteIP != nil ? "session closed immediately after connect" : "CSSH reconnect failed")
        resolveHostKeyPrompt(accepted: false)
        resolveSecretPrompt(value: nil)
        session.shutdown()
        return .failed(classification: Self.classifyLibsshFailure(reason: reason), reason: reason)
    }

    /// Points the proxy layer at a replacement CSSH session. When local listeners are already
    /// alive behind `libsshSessionBox`, swaps the session atomically so clients never experience
    /// connection refusals while listeners rebind.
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

        if let box = libsshSessionBox, socksServer != nil {
            box.replace(with: session)
            activeRemoteIP = remoteIP
            isReconnecting = false
            supervisor.markConnected()
            setProxyKillSwitchBlocking(false)
            let socksPort = Int(socksServer?.port ?? UInt16(profile.socksPort))
            state = .connected(
                utunName: activeUtunName,
                remoteIP: remoteIP,
                socksPort: socksPort
            )
            recordEvent(category: .cssh, eventName: "cssh_swapped", reasonCode: "in_place_swap")
            endRecoveryEpisode("recovered")
            appendLog("[CSSH] Reconnected SSH session (swapped live transport without dropping local listeners)")
            return
        }

        // Preserve the running byte totals if a full listener rebind is required.
        uiUpdates.flushNow()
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

        let box = LibsshSessionBox(session)
        libsshSessionBox = box
        let transport = TunnelTransport.libssh2(box)
        tunnelTransport = transport
        activeRemoteIP = remoteIP

        do {
            let started = try startLocalProxies(transport: transport, profile: profile)
            isReconnecting = false
            supervisor.markConnected()
            setProxyKillSwitchBlocking(false)
            state = .connected(
                utunName: activeUtunName,
                remoteIP: remoteIP,
                socksPort: Int(started.socksPort)
            )
            recordEvent(category: .cssh, eventName: "cssh_rebound", reasonCode: "listeners_rebound")
            endRecoveryEpisode("recovered")
            appendLog("[CSSH] Reconnected SSH session and rebound local proxies")
        } catch {
            appendLog("[CSSH] Reconnected but could not rebind local proxies: \(error.localizedDescription)")
            disconnectSync(nextState: .error(error.localizedDescription))
        }
    }

    private func dropTunnel() {
        tunnelHelper?.stop()
        tunnelHelper = nil
        supersededHelper?.stop()
        supersededHelper = nil
        tunnelRun = nil
        isHoldingTunnel = false
        tunnelHeldSince = nil
        heldDialAddress = nil
    }

    /// Asks the helper for a rebuild when the uplink comes back during a failover, as
    /// `startConnectivityObservers` does while connected: the helper's pin on the gateway must
    /// not outlive its network, and the helper cannot see a new network with the same addresses.
    private func watchNetworkWhileHolding() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let current = NetworkPathSnapshot(
                isUp: path.status == .satisfied,
                interfaces: NetworkPathSnapshot.uplinkInterfaces(from: path.availableInterfaces.map(\.name))
            )
            Task { @MainActor [weak self, weak monitor] in
                guard let self, let monitor, self.heldPathMonitor === monitor else { return }
                // The first update is compared with what `pathMonitor` saw last.
                let previous = self.lastPathSnapshot
                self.lastPathSnapshot = current
                guard let previous, NetworkPathSnapshot.returnedFromNoUplink(from: previous, to: current),
                      self.tunnelRun != nil, let helper = self.tunnelHelper else { return }
                await self.sendHelperRouteRefresh(helper, reasonCode: "uplink_returned", reason: "the uplink came back during the failover")
            }
        }
        heldPathMonitor = monitor
        monitor.start(queue: probeQueue)
    }

    /// Connects to `profile`. When the Full VPN is connected to another VPS, moves it there the
    /// way a failover does: the tunnel stays up and traffic stays blocked until `profile` is
    /// connected. Before Sprint 18 a change by hand disconnected first, and traffic took the
    /// Mac's own route for a few seconds (round 22: 4 s at two hourly changes).
    func connectOrSwitch(to profile: VPNProfile) {
        if state.isConnected, activeProfile?.id == profile.id { return }
        if let refusal = profile.vpnRefusal {
            // Refuse before disconnecting, so the VPN in use is left alone.
            appendLog("[VPN] Not switching: \(refusal)")
            return
        }
        guard state.isConnected, Self.canSwitchKeepingTunnel(from: activeProfile, to: profile, tunnelUp: tunnelRun != nil) else {
            if state.isConnected || state.isBusy { disconnect() }
            store.selectedProfileId = profile.id
            connect(profile: profile)
            return
        }
        let attemptId = connectionAttemptId
        store.selectedProfileId = profile.id
        Task { @MainActor in
            // Names can still be looked up through the VPN now, but not once traffic is held.
            let host = JumpHost.firstHop(of: profile).host
            if Self.heldTunnelAddress(hostname: host, known: self.knownAddresses) == nil {
                let address = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        cont.resume(returning: SocketSession.resolveIPv4(hostname: host))
                    }
                }
                if let address { self.knownAddresses[host.lowercased()] = address }
            }
            // The user may have disconnected, or a reconnect begun, meanwhile.
            guard self.connectionAttemptId == attemptId, self.state.isConnected,
                  self.activeProfile?.id != profile.id else { return }
            guard Self.heldTunnelAddress(hostname: host, known: self.knownAddresses) != nil,
                  self.canHoldTunnel(for: profile) else {
                self.appendLog("[VPN] Switching to \(profile.name) by disconnecting first; traffic is not protected until it connects")
                self.disconnect()
                self.connect(profile: profile)
                return
            }
            self.appendLog("[VPN] Switching to \(profile.name); keeping \(self.activeUtunName ?? "the tunnel") up, so traffic stays blocked until it is connected")
            self.recordEvent(category: .helper, eventName: "switch_tunnel_held", reasonCode: "user_switch", detail: self.activeUtunName ?? "")
            self.disconnectSync(nextState: .disconnected, holdTunnel: true)
            self.connect(profile: profile, holdingTunnel: true)
        }
    }

    /// Whether a change by hand from `current` to `next` can keep the tunnel up: both use the
    /// Full VPN and its tunnel is running.
    nonisolated static func canSwitchKeepingTunnel(from current: VPNProfile?, to next: VPNProfile, tunnelUp: Bool) -> Bool {
        guard let current, tunnelUp, current.id != next.id else { return false }
        return current.proxyMode == .fullVPN && next.proxyMode == .fullVPN
    }

    private func failOver(to profile: VPNProfile, failures: Int) {
        store.selectedProfileId = profile.id
        let hold = canHoldTunnel(for: profile)
        if hold, !isHoldingTunnel {
            appendLog("[VPN] Keeping \(activeUtunName ?? "the tunnel") up; traffic stays blocked until \(profile.name) is connected")
            recordEvent(category: .helper, eventName: "failover_tunnel_held", reasonCode: "failover", detail: activeUtunName ?? "")
        }
        disconnectSync(nextState: .disconnected, holdTunnel: hold)
        connect(profile: profile, holdingTunnel: hold)
        // After `connect`, which clears it: a connection the user starts is not a failover.
        failoverFailures = failures
    }

    /// Keeps trying when the VPS that a failover chose cannot be reached either. Round 18: the
    /// backup reset the first handshake, the app stopped there, and the Mac stayed without the
    /// VPN for 25 minutes until the user connected by hand.
    ///
    /// - Parameter isLocal: the failure was in this Mac's helper, not at the VPS.
    private func continueFailover(afterFailure reason: String, isLocal: Bool = false) -> Bool {
        guard case .connecting = state,
              let failures = failoverFailures,
              store.autoFailover,
              let current = activeProfile,
              let delay = Self.failoverRetryDelay(failures: failures, reason: reason) else { return false }
        // A fault of this Mac's own network says nothing about the VPS, so stay with it.
        let next = isLocal || Self.localNetworkFault(reason) != nil ? current : nextFailoverProfile(after: current.id) ?? current
        appendLog(isLocal
            ? "[VPN] Trying \(next.name) again in \(delay) s"
            : "[VPN] \(current.name) could not be reached either; trying \(next.name) in \(delay) s")
        disconnectSync(nextState: .reconnecting("Trying \(next.name) in \(delay)s..."), holdTunnel: canHoldTunnel(for: next))
        failoverRetryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self.failOver(to: next, failures: failures + 1)
        }
        return true
    }

    /// Seconds to wait after a failover's connection failed, or nil when it must not go on
    /// without the user.
    nonisolated static func failoverRetryDelay(failures: Int, reason: String) -> UInt64? {
        switch classifyLibsshFailure(reason: reason) {
        case .hostKeyMismatch, .userCancelled:
            return nil
        case .authenticationFailed, .networkFailure, .timedOut:
            return reconnectDelaySeconds(attempt: failures + 1, maxDelaySeconds: 60)
        }
    }

    /// What a helper run was started with, apart from the VPS.
    struct TunnelRunSettings: Equatable {
        var socksPort: UInt16
        var ipv6TcpEnabled: Bool
        var bypassCidrs: [String]
        var proxyCidrs: [String]
        var dnsServers: [String]
        var hevConfig: HevTunnelConfig

        init(profile: VPNProfile, ipv6TcpEnabled: Bool) {
            socksPort = UInt16(clamping: max(1024, min(65535, profile.socksPort)))
            self.ipv6TcpEnabled = ipv6TcpEnabled
            bypassCidrs = SplitTunnelCIDR.effectiveBypassCIDRs(
                bypassLAN: profile.bypassLAN,
                bypassChinaIPs: profile.bypassChinaIPs,
                customBypassCIDRs: profile.customBypassCIDRs
            )
            proxyCidrs = profile.customProxyCIDRs.compactMap(SplitTunnelCIDR.normalize)
            dnsServers = profile.dnsServers
            hevConfig = profile.hevConfig
        }

        /// Whether a run started with these settings can carry a connection that wants `wanted`.
        /// A run without IPv6 TCP still works for a VPS that has it; the reverse would accept
        /// IPv6 connections that the VPS cannot make.
        func serves(_ wanted: TunnelRunSettings) -> Bool {
            var wanted = wanted
            if !ipv6TcpEnabled { wanted.ipv6TcpEnabled = false }
            return self == wanted
        }
    }

    private struct TunnelRun {
        let settings: TunnelRunSettings
        let utunName: String
    }

    /// Whether a failover to `next` can leave the current tunnel up while it connects.
    private func canHoldTunnel(for next: VPNProfile) -> Bool {
        guard let helper = tunnelHelper, !isRepairingHelper, supersededHelper == nil,
              tunnelRun != nil || (isHoldingTunnel && helper.mayHoldKillSwitch) else { return false }
        // The helper routes the first hop around the tunnel: the jump host for a jump profile. A
        // `-J` text whose first hop is a name cannot be used while names cannot be looked up.
        if JumpHost.structured(next) == nil, JumpHost.freeText(next) != nil {
            let first = JumpHost.firstHop(of: next).host
            guard Self.isIPv4Address(first) || Self.isIPv6Address(first) else {
                appendLog("[VPN] \(next.name)'s ProxyJump text starts with a name, which cannot be looked up past the tunnel; taking the tunnel down, so traffic is not protected until it connects")
                return false
            }
        }
        return true
    }

    /// The address to dial for `profile` while a held tunnel keeps names from being looked up.
    nonisolated static func heldTunnelAddress(hostname: String, known: [String: String]) -> String? {
        let host = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        if isIPv4Address(host) || isIPv6Address(host) { return host }
        return known[host.lowercased()]
    }

    /// The jump host may use the password helper only when it logs in with the VPS's own key:
    /// then the helper can only be asked for that key's passphrase.
    nonisolated static func jumpMayUseAskpass(profile: VPNProfile, vpsKeyPath: String?, secret: String?) -> Bool {
        guard profile.authMode == .sshKey, !(secret ?? "").isEmpty,
              let jumpKey = JumpHost.structured(profile)?.keyPath, let vpsKeyPath else { return false }
        return jumpKey == SshConfigParser.expandPath(vpsKeyPath)
    }

    /// Jump host names the password helper must refuse, leaving out the VPS's own name.
    nonisolated static func askpassDenyHosts(for profile: VPNProfile) -> [String] {
        let vps = profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return JumpHost.hostNames(profile).filter { $0.lowercased() != vps }
    }

    private func dialAddressOverride(for profile: VPNProfile) -> String? {
        guard let heldDialAddress,
              heldDialAddress != JumpHost.firstHop(of: profile).host else { return nil }
        return heldDialAddress
    }

    /// Lets ssh reach `profile`'s VPS past the held tunnel: first through the PF rules, when the
    /// system kill switch is on, then by a route outside utun. Returns false when the connection
    /// attempt must not go on; the next one is scheduled then.
    private func pointHeldTunnel(at profile: VPNProfile, attemptId: UUID) async -> Bool {
        guard let helper = tunnelHelper else { return true }
        let firstHop = JumpHost.firstHop(of: profile)
        guard let address = Self.heldTunnelAddress(hostname: firstHop.host, known: knownAddresses) else {
            failHeldAttempt("The address of \(firstHop.host) is not known, and names cannot be looked up while traffic is blocked", isLocal: false)
            return false
        }
        if helper.mayHoldKillSwitch {
            let bypass = tunnelRun?.settings.bypassCidrs
                ?? TunnelRunSettings(profile: profile, ipv6TcpEnabled: false).bypassCidrs
            let outcome = await helper.confirmSystemKillSwitch(vpsIP: address, sshPort: JumpHost.firstHop(of: profile).port, bypassCidrs: bypass)
            guard connectionAttemptId == attemptId else { return false }
            switch outcome {
            case .confirmed:
                break
            case .notOwner(let reason):
                appendLog("[VPN] The kept tunnel is gone (\(reason)); connecting without it")
                dropTunnel()
                return true
            case .failed(let reason):
                failHeldAttempt("The system kill switch could not be changed to let ssh through (\(reason))", isLocal: true)
                return false
            }
        }
        if tunnelRun != nil {
            let error = await helper.moveVpsRoute(to: address)
            guard connectionAttemptId == attemptId else { return false }
            // The run may have ended meanwhile; without it there is no route to move.
            if let error, tunnelRun != nil {
                failHeldAttempt("The route to \(address) could not be set (\(error))", isLocal: true)
                return false
            }
        }
        if isHoldingTunnel { heldDialAddress = address }
        return true
    }

    private func failHeldAttempt(_ reason: String, isLocal: Bool) {
        appendLog("[VPN] \(reason)")
        recordEvent(category: .helper, eventName: "failover_tunnel_not_moved", reasonCode: isLocal ? "helper_error" : "unknown_address", detail: reason)
        if continueFailover(afterFailure: reason, isLocal: isLocal) { return }
        disconnectSync(nextState: .error(reason))
    }

    /// Remembers where the profiles' servers are while names can be looked up.
    private func rememberAddresses(connected profile: VPNProfile, remoteIP: String, attemptId: UUID) {
        let current = JumpHost.firstHop(of: profile).host.lowercased()
        if Self.isIPv4Address(remoteIP) || Self.isIPv6Address(remoteIP) {
            knownAddresses[current] = remoteIP
        }
        guard store.autoFailover else { return }
        let others = Set(store.profiles.map { JumpHost.firstHop(of: $0).host.lowercased() })
            .filter { !$0.isEmpty && $0 != current && !Self.isIPv4Address($0) && !Self.isIPv6Address($0) }
        guard !others.isEmpty else { return }
        Task { @MainActor in
            for host in others {
                let address = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                    DispatchQueue.global(qos: .utility).async {
                        cont.resume(returning: SocketSession.resolveIPv4(hostname: host))
                    }
                }
                guard self.connectionAttemptId == attemptId else { return }
                if let address { self.knownAddresses[host] = address }
            }
        }
    }

    private func startRun(
        _ helper: TunnelHelperClient,
        settings: TunnelRunSettings,
        profile: VPNProfile,
        remoteIP: String,
        enableSystemKillSwitch: Bool
    ) async throws -> String {
        try await helper.start(
            socksPort: settings.socksPort,
            vpsIP: remoteIP,
            sshPort: JumpHost.firstHop(of: profile).port,
            ipv6TcpEnabled: settings.ipv6TcpEnabled,
            bypassCidrs: settings.bypassCidrs,
            proxyCidrs: settings.proxyCidrs,
            dnsServers: settings.dnsServers,
            hevConfig: settings.hevConfig,
            enableSystemKillSwitch: enableSystemKillSwitch
        )
    }

    /// Puts `profile`'s system kill switch setting in force on the held run, which the new VPS
    /// now serves.
    private func takeOverHeldTunnel(_ held: TunnelHelperClient, profile: VPNProfile, remoteIP: String, settings: TunnelRunSettings) async throws {
        if profile.systemKillSwitch {
            if let error = await held.setSystemKillSwitch(
                block: true, vpsIP: remoteIP, sshPort: JumpHost.firstHop(of: profile).port, bypassCidrs: settings.bypassCidrs
            ) {
                throw NSError(domain: "VPNManager", code: -3, userInfo: [NSLocalizedDescriptionKey: "System kill switch not confirmed: \(error)"])
            }
        } else if held.mayHoldKillSwitch {
            await releaseKillSwitch(held, remoteIP: remoteIP, sshPort: JumpHost.firstHop(of: profile).port)
        }
    }

    private func releaseKillSwitch(_ helper: TunnelHelperClient, remoteIP: String, sshPort: Int) async {
        if let error = await helper.setSystemKillSwitch(block: false, vpsIP: remoteIP, sshPort: sshPort) {
            appendLog("[VPN] The system kill switch could not be released (\(error)); it stays on until you disconnect")
        }
    }

    /// Replaces the held run with one that has `profile`'s settings. PF blocks traffic outside
    /// the tunnel in between, whether or not the profile uses the system kill switch.
    /// Returns nil when the connection attempt is no longer the current one.
    private func replaceHeldTunnel(
        _ held: TunnelHelperClient,
        settings: TunnelRunSettings,
        profile: VPNProfile,
        remoteIP: String,
        attemptId: UUID
    ) async throws -> (helper: TunnelHelperClient, utunName: String)? {
        appendLog("[VPN] \(profile.name) needs other tunnel settings; replacing the kept tunnel with traffic blocked")
        let outcome = await held.confirmSystemKillSwitch(vpsIP: remoteIP, sshPort: JumpHost.firstHop(of: profile).port, bypassCidrs: settings.bypassCidrs)
        guard connectionAttemptId == attemptId else { return nil }
        let blocked = outcome == .confirmed
        if !blocked {
            appendLog("[VPN] Traffic could not be blocked for the replacement (\(outcome)); it may leave outside the VPN for a few seconds")
        }
        held.stopWatching()
        supersededHelper = held
        isHoldingTunnel = false
        tunnelRun = nil
        let helper = configureHelperClient()
        // The new run's start stops the held one. This stop matters only when that start never
        // reached the daemon, and changes nothing otherwise.
        defer {
            held.stop()
            if supersededHelper === held { supersededHelper = nil }
        }
        let utunName = try await startRun(
            helper,
            settings: settings,
            profile: profile,
            remoteIP: remoteIP,
            enableSystemKillSwitch: blocked || profile.systemKillSwitch
        )
        guard connectionAttemptId == attemptId else {
            helper.stop()
            return nil
        }
        if blocked, !profile.systemKillSwitch {
            await releaseKillSwitch(helper, remoteIP: remoteIP, sshPort: JumpHost.firstHop(of: profile).port)
        }
        return (helper, utunName)
    }

    private func nextFailoverProfile(after failedId: UUID?) -> VPNProfile? {
        Self.nextFailoverProfile(in: store.profiles, after: failedId)
    }

    /// The profile after `failedId` in list order, skipping profiles not used as a VPN.
    /// Nil when there is no other VPN profile to move to.
    nonisolated static func nextFailoverProfile(in profiles: [VPNProfile], after failedId: UUID?) -> VPNProfile? {
        guard let failedId, let idx = profiles.firstIndex(where: { $0.id == failedId }) else {
            return profiles.first(where: \.vpnAllowed)
        }
        for step in 1..<max(profiles.count, 1) {
            let candidate = profiles[(idx + step) % profiles.count]
            if candidate.vpnAllowed { return candidate }
        }
        return nil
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
                // The built-in client never serves a jump profile (see `connect`).
                jumpArguments: [],
                askpassDenyHosts: [],
                identityAgent: profile.identityAgent.trimmingCharacters(in: .whitespacesAndNewlines),
                keepalive: profile.sshKeepalive,
                dialAddress: dialAddressOverride(for: profile)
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
                guard let installed = self.installSupervisorPool(procs, attemptId: attemptId),
                      let pool = self.openSshPool else {
                    procs.forEach { $0.stop() }
                    throw NSError(
                        domain: "VPNManager",
                        code: -2,
                        userInfo: [NSLocalizedDescriptionKey: "All launched OpenSSH workers exited before tunnel activation"]
                    )
                }
                appendLog("[ssh] OpenSSH pool ready (\(installed.accepted.count) multiplexed connections)")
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
        let chosenTransport: TunnelTransport
        if let transport {
            self.libsshSessionBox = nil
            chosenTransport = transport
        } else {
            let box = LibsshSessionBox(session)
            self.libsshSessionBox = box
            chosenTransport = .libssh2(box)
        }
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
            udpgwPort: UInt16(clamping: max(1, min(65535, profile.udpgwPort))),
            blockIPv6Dns: profile.blockIPv6Dns,
            metricsCollector: metricsCollector
        ) { [weak self] conns, tx, rx in
            Task { @MainActor in
                // Ignore late stats tasks queued by a previous server before stop()/rebind.
                guard let self, let expected = serverRef.value, self.socksServer === expected else { return }
                // Counters are offset so a listener rebind during reconnect does not appear
                // to the user as the session's totals resetting to zero.
                let nextTx = self.trafficBaseTx &+ tx
                let nextRx = self.trafficBaseRx &+ rx
                self.pendingTraffic = (conns, nextTx, nextRx)
                self.uiUpdates.request()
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
            allowPacDirectFallback: profile.allowPacDirectFallback,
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

        if isHoldingTunnel, profile.proxyMode != .fullVPN {
            appendLog("[VPN] \(profile.name) does not use Full VPN mode; taking the kept tunnel down")
            dropTunnel()
        }

        switch profile.proxyMode {
        case .localOnly:
            self.activeUtunName = nil
            state = .connected(utunName: nil, remoteIP: remoteIP, socksPort: Int(port))
            supervisor.markConnected()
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
                supervisor.markConnected()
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

        Task {
            let ipv6Supported = await self.probeIPv6Support(socksPort: port)
            guard self.connectionAttemptId == attemptId else { return }
            if !ipv6Supported {
                self.appendLog("[VPN] VPS IPv6 unreachable; disabling IPv6 TCP listener on utun for instant IPv4 fallback")
            }
            do {
                var settings = TunnelRunSettings(profile: profile, ipv6TcpEnabled: ipv6Supported)
                let utunName: String
                var pausedExitNode = false
                let heldSince = self.tunnelHeldSince
                if self.isHoldingTunnel, let held = self.tunnelHelper {
                    if let run = self.tunnelRun, run.settings.serves(settings) {
                        try await self.takeOverHeldTunnel(held, profile: profile, remoteIP: remoteIP, settings: settings)
                        // Not stopped here when stale: another failover may be holding it.
                        guard self.connectionAttemptId == attemptId else { return }
                        guard self.tunnelHelper === held, self.tunnelRun != nil else {
                            throw NSError(domain: "VPNManager", code: -4, userInfo: [NSLocalizedDescriptionKey: "The kept tunnel stopped"])
                        }
                        settings = run.settings
                        utunName = run.utunName
                    } else {
                        guard let replacement = try await self.replaceHeldTunnel(
                            held, settings: settings, profile: profile, remoteIP: remoteIP, attemptId: attemptId
                        ) else { return }
                        guard self.connectionAttemptId == attemptId else {
                            replacement.helper.stop()
                            return
                        }
                        utunName = replacement.utunName
                        pausedExitNode = replacement.helper.tailscaleExitNodePausedOnStart
                    }
                } else {
                    let helper = self.configureHelperClient()
                    utunName = try await self.startRun(
                        helper,
                        settings: settings,
                        profile: profile,
                        remoteIP: remoteIP,
                        enableSystemKillSwitch: profile.systemKillSwitch
                    )
                    guard self.connectionAttemptId == attemptId else {
                        helper.stop()
                        return
                    }
                    pausedExitNode = helper.tailscaleExitNodePausedOnStart
                }
                self.tunnelRun = TunnelRun(settings: settings, utunName: utunName)
                self.isHoldingTunnel = false
                self.tunnelHeldSince = nil
                self.heldDialAddress = nil
                if let heldSince {
                    let seconds = Int(Date().timeIntervalSince(heldSince).rounded())
                    self.appendLog("[VPN] \(profile.name) took over after the failover; traffic was blocked for \(seconds) s")
                    self.recordEvent(category: .helper, eventName: "failover_tunnel_taken_over", reasonCode: "failover", detail: "\(utunName) after \(seconds) s")
                }
                self.rememberAddresses(connected: profile, remoteIP: remoteIP, attemptId: attemptId)
                self.refreshHelperStatus()
                self.activeUtunName = utunName
                self.appendLog("System-wide VPN active on \(utunName) (bypassing \(remoteIP))")
                self.state = .connected(utunName: utunName, remoteIP: remoteIP, socksPort: Int(port))
                self.supervisor.markConnected()
                self.reconcileDeadPoolWorkers()
                if let cfg = self.activeOpenSshConfig {
                    self.ensurePoolCapacity(config: cfg, attemptId: attemptId)
                }
                self.startConnectivityObservers(attemptId: attemptId)
                if pausedExitNode {
                    if let cfg = self.activeOpenSshConfig {
                        self.refreshOpenSshPool(
                            config: cfg,
                            attemptId: attemptId,
                            reason: "Tailscale Exit Node paused; moving SSH sockets to physical uplink"
                        )
                    } else if self.isLibsshTransportActive {
                        self.scheduleDebouncedNetworkRecovery(
                            attemptId: attemptId,
                            reason: "Tailscale Exit Node paused; moving SSH session to physical uplink",
                            forceImmediate: true
                        )
                    }
                }
            } catch {
                guard self.connectionAttemptId == attemptId else { return }
                self.refreshHelperStatus()
                self.appendLog("Failed to start utun VPN: \(error.localizedDescription)")
                if self.continueFailover(afterFailure: error.localizedDescription, isLocal: true) { return }
                self.disconnectSync(nextState: .error(error.localizedDescription))
            }
        }
    }

    /// Makes a new client the owner of the tunnel. Its callbacks belong to whatever connection
    /// `tunnelHelper` serves, because a failover hands the same run to the next VPS.
    private func configureHelperClient() -> TunnelHelperClient {
        let helper = TunnelHelperClient()
        helper.onLog = { [weak self] line in
            Task { @MainActor in
                self?.appendLog(line)
            }
        }
        helper.onUnexpectedStop = { [weak self, weak helper] status in
            Task { @MainActor in
                guard let self else { return }
                if let helper, self.tunnelHelper === helper, self.isHoldingTunnel {
                    self.heldTunnelStopped(helper, status: status)
                    return
                }
                let attemptId = self.connectionAttemptId
                guard helper != nil, self.tunnelHelper === helper,
                      let profile = self.activeProfile,
                      let remoteIP = self.activeRemoteIP,
                      (self.state.isConnected || self.isReconnecting) else {
                    self.recordStaleCallback(
                        "helper_stop",
                        detail: "run=\(helper?.diagnosticsRunId.map(Self.shortRunId) ?? "none") attempt=\(Self.shortId(attemptId)) status=\(status)"
                    )
                    return
                }
                let hasHealthyTransport = (self.openSshPool?.count ?? 0) > 0 || self.isLibsshTransportActive
                if hasHealthyTransport, !self.isRepairingHelper, self.helperRepairBudget.canEscalate() {
                    self.helperRepairBudget.recordEscalation()
                    self.appendLog("[helper] Tunnel helper stopped unexpectedly (\(status)); attempting component-local utun recovery...")
                    await self.restartTunnelHelperOnly(profile: profile, remoteIP: remoteIP, attemptId: attemptId)
                    return
                }
                self.appendLog("Tunnel helper stopped unexpectedly: \(status)")
                self.disconnectSync(nextState: .error("Tunnel stopped (\(status))"))
            }
        }
        helper.onNetworkRefresh = { [weak self, weak helper] fingerprint in
            Task { @MainActor in
                guard let self, let helper, self.tunnelHelper === helper, !self.isHoldingTunnel else { return }
                let attemptId = self.connectionAttemptId
                if let prev = self.lastPathSnapshot, let fingerprint {
                    self.lastPathSnapshot = NetworkPathSnapshot(
                        isUp: prev.isUp,
                        interfaces: prev.interfaces,
                        isExpensive: prev.isExpensive,
                        isConstrained: prev.isConstrained,
                        routeFingerprint: fingerprint
                    )
                }
                let detail = fingerprint.map { "physical gateway changed (\($0))" } ?? "physical gateway changed"
                self.scheduleDebouncedNetworkRecovery(attemptId: attemptId, reason: detail, forceImmediate: true)
            }
        }
        self.tunnelHelper = helper
        return helper
    }

    /// The held run ended by itself (hev crashed, or the daemon is gone). Its routes went with
    /// it. PF rules, if any, still block, so the client is kept to change and release them.
    private func heldTunnelStopped(_ helper: TunnelHelperClient, status: String) {
        tunnelRun = nil
        recordEvent(category: .helper, eventName: "failover_tunnel_lost", reasonCode: "helper_stopped", detail: status)
        if helper.mayHoldKillSwitch {
            appendLog("[VPN] The kept tunnel stopped (\(status)); the system kill switch still blocks traffic")
        } else {
            appendLog("[VPN] The kept tunnel stopped (\(status)); traffic is not protected until the next VPS is connected")
            dropTunnel()
        }
    }

    private func restartTunnelHelperOnly(profile: VPNProfile, remoteIP: String, attemptId: UUID) async {
        guard connectionAttemptId == attemptId, !isRepairingHelper else { return }
        isRepairingHelper = true
        defer { isRepairingHelper = false }
        let ownsEpisode = beginRecoveryEpisode("helper_repair", reason: "tunnel helper stopped unexpectedly")

        let oldHelper = tunnelHelper
        tunnelRun = nil
        var settings = TunnelRunSettings(profile: profile, ipv6TcpEnabled: false)
        let port = settings.socksPort
        let bypassCidrs = settings.bypassCidrs

        if let oldHelper {
            let gate = await Self.gateHelperRepair(
                protectionRequired: profile.systemKillSwitch,
                confirm: {
                    await oldHelper.confirmSystemKillSwitch(vpsIP: remoteIP, sshPort: JumpHost.firstHop(of: profile).port, bypassCidrs: bypassCidrs)
                },
                isCurrent: { [weak self] in
                    guard let self else { return false }
                    return self.connectionAttemptId == attemptId && self.tunnelHelper === oldHelper
                },
                onUnconfirmed: { [weak self] reason, attempt in
                    self?.noteUnconfirmedKillSwitch(reason, retryNumber: attempt)
                },
                sleep: { seconds in
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                }
            )
            switch gate {
            case .stale:
                return
            case .proceed:
                break
            case .protectedStart:
                appendLog("[helper] The stopped run no longer owns the system kill switch; the replacement takes it over before starting")
                recordEvent(category: .helper, eventName: "helper_repair_protected_start", reasonCode: "pf_owner_lost")
            }
        }
        _ = await oldHelper?.stopAsync(preserveKillSwitch: profile.systemKillSwitch)
        guard connectionAttemptId == attemptId else { return }

        let replacement = configureHelperClient()
        settings.ipv6TcpEnabled = await probeIPv6Support(socksPort: port)
        guard connectionAttemptId == attemptId else { return }
        do {
            let utunName = try await startRun(
                replacement,
                settings: settings,
                profile: profile,
                remoteIP: remoteIP,
                enableSystemKillSwitch: profile.systemKillSwitch
            )
            guard connectionAttemptId == attemptId else {
                replacement.stop()
                return
            }
            activeUtunName = utunName
            tunnelRun = TunnelRun(settings: settings, utunName: utunName)
            if !isReconnecting {
                state = .connected(utunName: utunName, remoteIP: remoteIP, socksPort: Int(port))
            }
            appendLog("[helper] Component-local utun recovery succeeded on \(utunName)")
            recordEvent(category: .helper, eventName: "helper_repaired", reasonCode: "utun_restarted", detail: utunName)
            if ownsEpisode { endRecoveryEpisode("recovered") }
        } catch {
            guard connectionAttemptId == attemptId else { return }
            appendLog("[helper] Component-local utun recovery failed: \(error.localizedDescription)")
            disconnectSync(nextState: .error("Tunnel recovery failed: \(error.localizedDescription)"))
        }
    }

    /// Sleeps shorter than this keep their workers; longer sleeps commonly outlive NAT/server TCP state.
    private static let wakeRefreshThreshold: TimeInterval = 60
    /// Ceiling on one CSSH reconnect attempt. Generous, because keyboard-interactive profiles
    /// have to wait for the user to answer the challenge prompt.
    private static let libsshConnectTimeoutSeconds: UInt64 = 90

    private func scheduleDebouncedNetworkRecovery(attemptId: UUID, reason: String, forceImmediate: Bool = false) {
        guard connectionAttemptId == attemptId,
              activeProfile?.autoReconnect == true,
              !isReconnecting,
              !isRefreshingPool else { return }

        debouncedRefreshTask?.cancel()
        let delay = pathDebouncer.delayBeforeTrigger(forceImmediate: forceImmediate)
        debouncedRefreshTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self,
                  !Task.isCancelled,
                  self.connectionAttemptId == attemptId,
                  self.activeProfile?.autoReconnect == true,
                  !self.isReconnecting,
                  !self.isRefreshingPool else { return }

            self.pathDebouncer.markTriggered()

            if let cfg = self.activeOpenSshConfig {
                if (self.openSshPool?.count ?? 0) == 0 {
                    self.startReconnectLoop(config: cfg, attemptId: attemptId)
                } else {
                    self.refreshOpenSshPool(config: cfg, attemptId: attemptId, reason: reason)
                }
            } else if self.isLibsshTransportActive, let libsshCfg = self.activeLibsshConfig {
                self.appendLog("[CSSH] \(reason); proactively replacing CSSH session")
                self.recordEvent(category: .cssh, eventName: "cssh_path_refresh", reasonCode: reason)
                self.startLibsshReconnectLoop(config: libsshCfg, attemptId: attemptId)
            }
        }
    }

    private func startConnectivityObservers(attemptId: UUID) {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        lastPathSnapshot = nil
        lastPathChangeAt = nil
        monitor.pathUpdateHandler = { [weak self] path in
            let isUp = path.status == .satisfied
            let uplinks = NetworkPathSnapshot.uplinkInterfaces(from: path.availableInterfaces.map(\.name))
            let probedRoute = (isUp && !uplinks.isEmpty) ? NetworkPathSnapshot.currentDefaultRouteFingerprint() : nil
            let snapshot = NetworkPathSnapshot(
                isUp: isUp,
                interfaces: uplinks,
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained,
                routeFingerprint: probedRoute
            )
            Task { @MainActor [weak self] in
                guard let self, self.connectionAttemptId == attemptId else { return }
                let effectiveSnapshot = NetworkPathSnapshot(
                    isUp: snapshot.isUp,
                    interfaces: snapshot.interfaces,
                    isExpensive: snapshot.isExpensive,
                    isConstrained: snapshot.isConstrained,
                    routeFingerprint: self.tunnelHelper == nil ? snapshot.routeFingerprint : nil
                )
                guard let previous = self.lastPathSnapshot else {
                    self.lastPathSnapshot = effectiveSnapshot
                    return
                }
                guard effectiveSnapshot != previous else { return }
                let resolvedRoute: String?
                if self.tunnelHelper != nil {
                    resolvedRoute = effectiveSnapshot.interfaces == previous.interfaces ? previous.routeFingerprint : nil
                } else {
                    resolvedRoute = effectiveSnapshot.routeFingerprint
                }
                let merged = NetworkPathSnapshot(
                    isUp: effectiveSnapshot.isUp,
                    interfaces: effectiveSnapshot.interfaces,
                    isExpensive: effectiveSnapshot.isExpensive,
                    isConstrained: effectiveSnapshot.isConstrained,
                    routeFingerprint: resolvedRoute
                )
                self.lastPathSnapshot = merged
                self.lastPathChangeAt = Date()
                self.appendLog("[Network] Path changed (\(merged.summary))")
                self.recordEvent(category: .sshPath, eventName: "path_changed", reasonCode: merged.summary, networkFingerprint: merged.summary)

                // System Proxy mode configures per-service settings, so a newly joined or
                // newly primary service would otherwise carry no proxy and egress directly.
                if self.systemProxyActive, merged.isUp,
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

                guard merged.isUp else { return }
                // The helper pins the gateway's ARP entry, and a pin must not outlive its network.
                // The helper sees a new gateway or address itself, but not a new network that has
                // the same ones. Not throttled, and not counted against the throttle: an ssh
                // failure moments later must still be able to ask.
                if NetworkPathSnapshot.returnedFromNoUplink(from: previous, to: merged), let helper = self.tunnelHelper {
                    Task { @MainActor [weak self] in
                        guard let self, self.connectionAttemptId == attemptId else { return }
                        await self.sendHelperRouteRefresh(helper, reasonCode: "uplink_returned", reason: "the uplink came back")
                    }
                }
                if self.activeOpenSshConfig != nil && (self.openSshPool?.count ?? 0) == 0 {
                    self.scheduleDebouncedNetworkRecovery(attemptId: attemptId, reason: "network path restored", forceImmediate: true)
                } else if NetworkPathSnapshot.requiresWorkerRefresh(from: previous, to: merged) {
                    self.scheduleDebouncedNetworkRecovery(attemptId: attemptId, reason: "network path changed")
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
                self.recordEvent(category: .sshPath, eventName: "system_wake", reasonCode: "wake_\(Int(sleptFor))s")
                guard self.activeProfile?.autoReconnect == true,
                      !self.isReconnecting,
                      !self.isRefreshingPool else { return }
                if self.activeOpenSshConfig != nil && (self.openSshPool?.count ?? 0) == 0 {
                    self.scheduleDebouncedNetworkRecovery(attemptId: attemptId, reason: "woke with empty pool", forceImmediate: true)
                } else if sleptFor >= Self.wakeRefreshThreshold {
                    self.scheduleDebouncedNetworkRecovery(attemptId: attemptId, reason: "woke after \(Int(sleptFor))s sleep", forceImmediate: true)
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

    static let defaultWebsiteTargets: [(host: String, label: String)] = [
        ("google.com", "Google"),
        ("apple.com", "Apple"),
        ("claude.ai", "Claude"),
        ("chatgpt.com", "ChatGPT"),
        ("microsoft.com", "Microsoft"),
        ("github.com", "GitHub"),
        ("cloudflare.com", "Cloudflare"),
        ("youtube.com", "YouTube"),
        ("wikipedia.org", "Wikipedia"),
        ("amazon.com", "Amazon")
    ]

    nonisolated static func normalizeWebsiteHost(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://"), let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
            trimmed = host
        } else {
            if let slash = trimmed.firstIndex(of: "/") {
                trimmed = String(trimmed[..<slash])
            }
            if let colon = trimmed.firstIndex(of: ":") {
                trimmed = String(trimmed[..<colon])
            }
        }
        let lower = trimmed.lowercased()
        guard !lower.isEmpty,
              lower.contains("."),
              lower.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
            return nil
        }
        return lower
    }

    nonisolated static let maxWebsiteDiagnosticConcurrency = 3

    nonisolated static func isWebsiteHttpStatusReachable(_ statusCode: Int) -> Bool {
        (200...499).contains(statusCode)
    }

    nonisolated static func formatWebsiteDiagnosticError(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == (kCFErrorDomainCFNetwork as String), nsError.code == 310 {
            return "SOCKS5/TLS handshake failed or timed out (CFNetwork 310)"
        }
        return error.localizedDescription
    }

    static func runBoundedDiagnosticProbes<Target: Sendable, Result: Sendable>(
        targets: [Target],
        maxConcurrency: Int = maxWebsiteDiagnosticConcurrency,
        probe: @escaping @Sendable (Target) async -> Result,
        onResult: (Result) -> Bool
    ) async {
        guard !targets.isEmpty else { return }
        let limit = max(1, min(maxConcurrency, targets.count))
        var nextIndex = 0
        await withTaskGroup(of: Result.self) { group in
            while nextIndex < limit {
                let target = targets[nextIndex]
                nextIndex += 1
                group.addTask { await probe(target) }
            }
            for await result in group {
                guard onResult(result) else {
                    group.cancelAll()
                    return
                }
                if nextIndex < targets.count {
                    let target = targets[nextIndex]
                    nextIndex += 1
                    group.addTask { await probe(target) }
                }
            }
        }
    }

    // MARK: - Throughput benchmark

    static let benchmarkDownloadBytes = 10_000_000
    static let benchmarkUploadBytes = 2_000_000
    static let benchmarkHistoryLimit = 10
    static let websiteCheckHistoryLimit = 10
    /// Single transfers vary several-fold on lossy long-haul paths, so each benchmark takes
    /// the median of this many rounds.
    static let benchmarkRounds = 3

    /// Measures egress IP, latency, download and upload against Cloudflare's speed endpoints,
    /// over the VPN tunnel when it is up and over the system network otherwise. Using the same
    /// method on both routes makes the results comparable (e.g. VPN vs a Tailscale exit node).
    func runThroughputBenchmark() {
        guard !isRunningBenchmark else { return }
        let socksPort = socksServer?.port
        let path = diagnosticsRouteLabel
        // The VPS address the tunnel uses; its host route bypasses utun, so a plain TCP connect
        // to it measures the network round trip with no tunnel in the way.
        let vpsEndpoint: (host: String, port: Int)? = socksPort == nil ? nil : activeRemoteIP.flatMap { ip in
            activeProfile.map { (host: ip, port: $0.port) }
        }
        isRunningBenchmark = true
        benchmarkProgress = "Checking egress IP…"
        appendLog("[Bench] Starting throughput benchmark \(diagnosticsRouteDescription)")

        Task { @MainActor [weak self] in
            guard let self else { return }
            let session = Self.diagnosticsSession(socksPort: socksPort, requestTimeout: 20, resourceTimeout: 40)
            defer { session.invalidateAndCancel() }

            let trace = await Self.fetchCloudflareTrace(session: session)
            var tunnelOpen: Int?
            var vpsRoundTrip: Int?
            if let socksPort {
                if let vpsEndpoint {
                    self.benchmarkProgress = "Measuring round trip to the VPS…"
                    vpsRoundTrip = await Self.measureTcpConnectMs(host: vpsEndpoint.host, port: vpsEndpoint.port)
                }
                self.benchmarkProgress = "Measuring tunnel open time…"
                tunnelOpen = await Self.measureTunnelOpenMs(socksPort: socksPort)
            }
            var latencies: [Int] = []
            var downs: [Double] = []
            var ups: [Double] = []
            let rounds = Self.benchmarkRounds
            for round in 1...rounds {
                self.benchmarkProgress = "Round \(round)/\(rounds): latency…"
                if let latency = await Self.measureLatencyMs(session: session) { latencies.append(latency) }
                self.benchmarkProgress = "Round \(round)/\(rounds): download (\(Self.benchmarkDownloadBytes / 1_000_000) MB)…"
                if let down = await Self.measureDownloadMbps(session: session, bytes: Self.benchmarkDownloadBytes) { downs.append(down) }
                self.benchmarkProgress = "Round \(round)/\(rounds): upload (\(Self.benchmarkUploadBytes / 1_000_000) MB)…"
                if let up = await Self.measureUploadMbps(session: session, bytes: Self.benchmarkUploadBytes) { ups.append(up) }
            }

            let allFailed = trace == nil && latencies.isEmpty && downs.isEmpty && ups.isEmpty
            var result = ThroughputBenchmarkResult(
                id: UUID(),
                finishedAt: Date(),
                path: path,
                egressIP: trace?.ip,
                colo: trace?.colo,
                latencyMs: latencies.min(),
                downloadMbps: ThroughputBenchmarkResult.median(downs),
                uploadMbps: ThroughputBenchmarkResult.median(ups),
                error: allFailed ? "speed.cloudflare.com unreachable on this route" : nil
            )
            result.downloadSamplesMbps = downs
            result.uploadSamplesMbps = ups
            result.tunnelOpenMs = tunnelOpen
            result.vpsRoundTripMs = vpsRoundTrip
            self.benchmarkHistory.insert(result, at: 0)
            if self.benchmarkHistory.count > Self.benchmarkHistoryLimit {
                self.benchmarkHistory.removeLast(self.benchmarkHistory.count - Self.benchmarkHistoryLimit)
            }
            self.isRunningBenchmark = false
            self.benchmarkProgress = ""
            self.appendLog("[Bench] \(result.summary)")
            if let breakdown = result.latencyBreakdown {
                self.appendLog("[Bench] \(breakdown)")
            }
        }
    }

    /// Best of `attempts` plain TCP connect times to `host:port` (SYN to SYN-ACK, one network
    /// round trip). Nil when every attempt fails or times out.
    nonisolated static func measureTcpConnectMs(
        host: String,
        port: Int,
        attempts: Int = 3,
        timeoutSeconds: Double = 5
    ) async -> Int? {
        guard (1...65535).contains(port), let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return nil }
        var best: Int?
        for _ in 0..<attempts {
            let elapsed: Int? = await withCheckedContinuation { cont in
                let queue = DispatchQueue(label: "swiftsshvpn.bench.vps-rtt")
                let parameters = NWParameters.tcp
                parameters.preferNoProxies = true
                let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
                let once = BenchmarkOnce()
                let start = DispatchTime.now().uptimeNanoseconds
                let finish: @Sendable (Int?) -> Void = { value in
                    guard once.claim() else { return }
                    connection.cancel()
                    cont.resume(returning: value)
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        finish(Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000))
                    case .failed, .waiting, .cancelled:
                        finish(nil)
                    default:
                        break
                    }
                }
                queue.asyncAfter(deadline: .now() + timeoutSeconds) { finish(nil) }
                connection.start(queue: queue)
            }
            if let elapsed { best = min(best ?? elapsed, elapsed) }
        }
        return best
    }

    /// Best of `attempts` times to open a stream to `host:port` through the local SOCKS server:
    /// the time from sending the SOCKS CONNECT to its success reply.
    nonisolated static func measureTunnelOpenMs(
        socksPort: UInt16,
        host: String = "speed.cloudflare.com",
        port: Int = 443,
        attempts: Int = 3
    ) async -> Int? {
        var best: Int?
        for _ in 0..<attempts {
            let elapsed: Int? = await withCheckedContinuation { cont in
                let queue = DispatchQueue(label: "swiftsshvpn.bench.tunnel-open")
                queue.async {
                    let start = DispatchTime.now().uptimeNanoseconds
                    // Kept alive by the completion closure until the dial finishes.
                    var dialing: PosixStream?
                    dialing = Socks5Dialer.dialPosix(
                        to: host,
                        port: port,
                        viaSocksPort: socksPort,
                        queue: queue,
                        timeoutSeconds: 10
                    ) { result in
                        _ = dialing
                        dialing = nil
                        switch result {
                        case .success(let opened):
                            let ms = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                            opened.0.close()
                            cont.resume(returning: ms)
                        case .failure:
                            cont.resume(returning: nil)
                        }
                    }
                }
            }
            if let elapsed { best = min(best ?? elapsed, elapsed) }
        }
        return best
    }

    nonisolated static func parseCloudflareTrace(_ text: String) -> (ip: String?, colo: String?) {
        var ip: String?
        var colo: String?
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("ip=") { ip = String(line.dropFirst(3)) }
            if line.hasPrefix("colo=") { colo = String(line.dropFirst(5)) }
        }
        return (ip, colo)
    }

    nonisolated private static func fetchCloudflareTrace(session: URLSession) async -> (ip: String?, colo: String?)? {
        guard let url = URL(string: "https://speed.cloudflare.com/cdn-cgi/trace"),
              let fetched = try? await session.data(from: url),
              (fetched.1 as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: fetched.0, encoding: .utf8) else {
            return nil
        }
        return parseCloudflareTrace(text)
    }

    /// Best of three tiny requests on a warm connection, which approximates round-trip time
    /// on the route without the TLS handshake.
    nonisolated private static func measureLatencyMs(session: URLSession) async -> Int? {
        guard let url = URL(string: "https://speed.cloudflare.com/__down?bytes=0") else { return nil }
        _ = try? await session.data(from: url) // warm up DNS, TCP and TLS
        var best: Int?
        for _ in 0..<3 {
            let start = Date()
            guard let fetched = try? await session.data(from: url),
                  (fetched.1 as? HTTPURLResponse)?.statusCode == 200 else { continue }
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            best = min(best ?? ms, ms)
        }
        return best
    }

    nonisolated private static func measureDownloadMbps(session: URLSession, bytes: Int) async -> Double? {
        guard let url = URL(string: "https://speed.cloudflare.com/__down?bytes=\(bytes)") else { return nil }
        let start = Date()
        guard let fetched = try? await session.data(from: url),
              (fetched.1 as? HTTPURLResponse)?.statusCode == 200,
              !fetched.0.isEmpty else { return nil }
        let seconds = max(0.001, Date().timeIntervalSince(start))
        return Double(fetched.0.count) * 8 / seconds / 1_000_000
    }

    nonisolated private static func measureUploadMbps(session: URLSession, bytes: Int) async -> Double? {
        guard let url = URL(string: "https://speed.cloudflare.com/__up") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let payload = Data(count: bytes)
        let start = Date()
        guard let uploaded = try? await session.upload(for: request, from: payload),
              let status = (uploaded.1 as? HTTPURLResponse)?.statusCode,
              (200..<300).contains(status) else { return nil }
        let seconds = max(0.001, Date().timeIntervalSince(start))
        return Double(bytes) * 8 / seconds / 1_000_000
    }

    private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    /// Where diagnostics traffic goes right now: through the local SOCKS tunnel while the VPN
    /// is up, otherwise straight over the system network (which is whatever the Mac routes
    /// through, such as a Tailscale exit node).
    var diagnosticsRouteDescription: String {
        if let port = socksServer?.port {
            return "through the VPN tunnel (SOCKS5 :\(port))"
        }
        return "directly over the system network (a Tailscale exit node, if active)"
    }

    private var diagnosticsRouteLabel: String {
        if socksServer != nil {
            return "VPN tunnel (\(activeProfile?.name ?? "VPS"))"
        }
        return "Direct (system network)"
    }

    /// An ephemeral session for diagnostics: through the SOCKS tunnel when `socksPort` is set,
    /// otherwise using the system's normal routing and proxy settings.
    nonisolated static func diagnosticsSession(
        socksPort: UInt16?,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval,
        delegate: URLSessionDelegate? = nil
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let socksPort {
            config.connectionProxyDictionary = [
                kCFNetworkProxiesSOCKSEnable as String: 1,
                kCFNetworkProxiesSOCKSProxy as String: "127.0.0.1",
                kCFNetworkProxiesSOCKSPort as String: Int(socksPort)
            ]
        }
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    func runWebsiteConnectivityTests(customDomain: String = "") {
        guard !isTestingWebsites else { return }
        // With the VPN down the checks run over the system network, so they can benchmark
        // other routes (a Tailscale exit node, plain ISP) the same way.
        let socksPort = socksServer?.port
        let boundAttemptId: UUID? = socksPort != nil ? connectionAttemptId : nil
        let isCurrent = { [weak self] () -> Bool in
            guard let self else { return false }
            return boundAttemptId == nil || self.connectionAttemptId == boundAttemptId
        }

        var targets = Self.defaultWebsiteTargets
        if let customHost = Self.normalizeWebsiteHost(customDomain),
           !targets.contains(where: { $0.host == customHost }) {
            targets.append((customHost, customHost))
        }

        isTestingWebsites = true
        websiteCheckResults = targets.map {
            WebsiteCheckResult(
                host: $0.host,
                label: $0.label,
                status: .pending,
                httpStatusCode: nil,
                latencyMs: nil,
                detail: "Testing…"
            )
        }
        websiteCheckPath = diagnosticsRouteLabel
        appendLog("[Verify] Probing \(targets.count) common websites \(diagnosticsRouteDescription)...")

        Task { @MainActor [weak self] in
            guard let self else { return }
            let session = Self.diagnosticsSession(
                socksPort: socksPort,
                requestTimeout: 10.0,
                resourceTimeout: 15.0,
                delegate: NoRedirectSessionDelegate()
            )
            defer { session.invalidateAndCancel() }

            // Cap concurrent HTTPS probes so diagnostics do not self-congest high-RTT SSH workers.
            await Self.runBoundedDiagnosticProbes(
                targets: targets,
                maxConcurrency: Self.maxWebsiteDiagnosticConcurrency,
                probe: { target in
                    await Self.probeHttpsWebsite(target: target, session: session)
                },
                onResult: { res in
                    guard isCurrent() else { return false }
                    if let idx = self.websiteCheckResults.firstIndex(where: { $0.host == res.host }) {
                        self.websiteCheckResults[idx] = res
                    }
                    return true
                }
            )

            guard isCurrent() else { return }
            self.isTestingWebsites = false
            self.websiteCheckHistory.insert(
                WebsiteCheckRun(id: UUID(), finishedAt: Date(), path: self.websiteCheckPath, results: self.websiteCheckResults),
                at: 0
            )
            if self.websiteCheckHistory.count > Self.websiteCheckHistoryLimit {
                self.websiteCheckHistory.removeLast(self.websiteCheckHistory.count - Self.websiteCheckHistoryLimit)
            }
            let reachableCount = self.websiteCheckResults.filter { $0.status == .reachable }.count
            let latencies = self.websiteCheckResults.compactMap(\.latencyMs)
            let avgMs = latencies.isEmpty ? 0 : (latencies.reduce(0, +) / latencies.count)
            self.appendLog("[Verify] Website checks complete (\(self.websiteCheckPath)): \(reachableCount)/\(self.websiteCheckResults.count) reachable (avg \(avgMs)ms)")
            self.recordEvent(
                category: .control,
                eventName: "website_diagnostics",
                reasonCode: reachableCount == self.websiteCheckResults.count ? "all_reachable" : "partial_failure",
                detail: "\(reachableCount)/\(self.websiteCheckResults.count) avg=\(avgMs)ms"
            )
        }
    }

    nonisolated private static func probeHttpsWebsite(
        target: (host: String, label: String),
        session: URLSession
    ) async -> WebsiteCheckResult {
        guard let url = URL(string: "https://\(target.host)/") else {
            return WebsiteCheckResult(
                host: target.host,
                label: target.label,
                status: .failed,
                httpStatusCode: nil,
                latencyMs: nil,
                detail: "Invalid URL",
                failedStage: .http
            )
        }
        return await probeWebsite(url: url, host: target.host, label: target.label, session: session)
    }

    /// Checks that `url` answers, without downloading it. Sends HEAD; if the site rejects HEAD
    /// (405/501) it retries once with a GET and stops reading after the headers. Redirects are
    /// not followed: the result reports where they point. Failures name the stage that failed.
    nonisolated static func probeWebsite(
        url: URL,
        host: String,
        label: String,
        session: URLSession,
        timeout: TimeInterval = 10.0
    ) async -> WebsiteCheckResult {
        let start = Date()
        func elapsedMs() -> Int { max(1, Int(Date().timeIntervalSince(start) * 1000)) }
        func failure(_ error: Error, note: String = "") -> WebsiteCheckResult {
            let stage = classifyWebsiteFailure(error)
            return WebsiteCheckResult(
                host: host,
                label: label,
                status: .failed,
                httpStatusCode: nil,
                latencyMs: elapsedMs(),
                detail: "\(stage.label): \(formatWebsiteDiagnosticError(error))\(note)",
                failedStage: stage
            )
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "HEAD"
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")

        var recorder = WebsiteProbeTaskRecorder()
        var http: HTTPURLResponse?
        var method = "HEAD"
        do {
            let (_, response) = try await session.data(for: request, delegate: recorder)
            http = response as? HTTPURLResponse
        } catch {
            return failure(error)
        }

        if let status = http?.statusCode, isHeadRejected(status) {
            // Bounded GET: one byte requested, and the body is never read.
            var get = request
            get.httpMethod = "GET"
            get.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            recorder = WebsiteProbeTaskRecorder()
            method = "GET"
            do {
                let (bytes, response) = try await session.bytes(for: get, delegate: recorder)
                bytes.task.cancel()
                http = response as? HTTPURLResponse
            } catch {
                return failure(error, note: " (GET after HEAD was rejected with HTTP \(status))")
            }
        }

        let elapsed = elapsedMs()
        let stages = recorder.stageSummary
        guard let http else {
            return WebsiteCheckResult(
                host: host, label: label, status: .reachable, httpStatusCode: nil,
                latencyMs: elapsed, detail: "OK · \(elapsed)ms\(stages.map { " · \($0)" } ?? "")"
            )
        }
        let code = http.statusCode
        var detail = "HTTP \(code)"
        if method == "GET" { detail += " (GET; HEAD not allowed)" }
        if (300...399).contains(code) {
            detail += " → \(redirectTarget(http.value(forHTTPHeaderField: "Location"), from: url))"
        }
        detail += " · \(elapsed)ms"
        if let stages { detail += " · \(stages)" }
        let reachable = isWebsiteHttpStatusReachable(code)
        return WebsiteCheckResult(
            host: host,
            label: label,
            status: reachable ? .reachable : .failed,
            httpStatusCode: code,
            latencyMs: elapsed,
            detail: detail,
            failedStage: reachable ? nil : .http
        )
    }

    /// Sites that refuse HEAD answer 405 (Method Not Allowed) or 501 (Not Implemented).
    nonisolated static func isHeadRejected(_ statusCode: Int) -> Bool {
        statusCode == 405 || statusCode == 501
    }

    /// The host (and path, when not just "/") a redirect points to, resolved against `base`.
    nonisolated static func redirectTarget(_ location: String?, from base: URL) -> String {
        guard let location, !location.isEmpty else { return "no Location header" }
        guard let resolved = URL(string: location, relativeTo: base)?.absoluteURL,
              let host = resolved.host else { return location }
        let path = resolved.path
        return path.isEmpty || path == "/" ? host : host + path
    }

    /// Which stage of a website check an error points to. Through the SOCKS tunnel the remote
    /// end does DNS and connects, so tunnel-level failures are reported as `.tunnel`.
    nonisolated static func classifyWebsiteFailure(_ error: Error) -> WebsiteCheckResult.Stage {
        let nsError = error as NSError
        if nsError.domain == (kCFErrorDomainCFNetwork as String) {
            // 100-199: SOCKS errors (310 is CFNetwork's generic SOCKS/TLS proxy handshake failure).
            if (100...199).contains(nsError.code) || nsError.code == 310 { return .tunnel }
        }
        guard nsError.domain == NSURLErrorDomain else { return .http }
        switch nsError.code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return .dns
        case NSURLErrorTimedOut:
            return .timeout
        case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet:
            return .connect
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired:
            return .tls
        default:
            return .http
        }
    }

    /// "DNS 4 · connect 88 · TLS 92 · first byte 85 ms" from the stage durations that apply.
    nonisolated static func websiteStageSummary(dnsMs: Int?, connectMs: Int?, tlsMs: Int?, firstByteMs: Int?) -> String? {
        let parts = [("DNS", dnsMs), ("connect", connectMs), ("TLS", tlsMs), ("first byte", firstByteMs)]
            .compactMap { name, ms in ms.map { "\(name) \($0)" } }
        return parts.isEmpty ? nil : parts.joined(separator: " · ") + " ms"
    }

    nonisolated static func updatedThroughputSamples(
        _ current: [ThroughputSample],
        txBytesPerSec: Double,
        rxBytesPerSec: Double,
        timestamp: Date = Date(),
        maxSamples: Int = 45
    ) -> [ThroughputSample]? {
        if txBytesPerSec == 0,
           rxBytesPerSec == 0,
           current.count >= 2,
           current.allSatisfy({ $0.txBytesPerSec == 0 && $0.rxBytesPerSec == 0 }) {
            return nil
        }
        var next = current
        next.append(ThroughputSample(timestamp: timestamp, txBytesPerSec: txBytesPerSec, rxBytesPerSec: rxBytesPerSec))
        if next.count > maxSamples {
            next.removeFirst(next.count - maxSamples)
        }
        return next
    }

    private func startThroughputSampler() {
        throughputTimer?.invalidate()
        lastSampledTx = bytesSent
        lastSampledRx = bytesReceived
        throughputSamples = []
        consecutiveAllQuarantinedTicks = 0
        throughputTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Brings the traffic counters up to date, in the same update as the rest.
                self.uiUpdates.flushNow()
                let txDelta = self.bytesSent >= self.lastSampledTx ? Double(self.bytesSent - self.lastSampledTx) : 0
                let rxDelta = self.bytesReceived >= self.lastSampledRx ? Double(self.bytesReceived - self.lastSampledRx) : 0
                self.lastSampledTx = self.bytesSent
                self.lastSampledRx = self.bytesReceived
                if self.currentTxRateBps != txDelta {
                    self.currentTxRateBps = txDelta
                }
                if self.currentRxRateBps != rxDelta {
                    self.currentRxRateBps = rxDelta
                }
                if let nextSamples = Self.updatedThroughputSamples(
                    self.throughputSamples,
                    txBytesPerSec: txDelta,
                    rxBytesPerSec: rxDelta
                ) {
                    self.throughputSamples = nextSamples
                }
                let nextMetrics = self.metricsCollector.buildSnapshot(
                    bytesSent: self.bytesSent,
                    bytesReceived: self.bytesReceived,
                    workers: self.currentWorkerMetricSnapshots()
                )
                if self.runtimeMetrics != nextMetrics {
                    self.runtimeMetrics = nextMetrics
                }
                let nextEvents = self.eventBuffer.snapshot()
                if self.diagnosticEvents != nextEvents {
                    self.diagnosticEvents = nextEvents
                }
                if self.state.isConnected,
                   !self.isReconnecting,
                   !self.isRefreshingPool,
                   !self.isProbingPoolLiveness,
                   let pool = self.openSshPool,
                   pool.areAllWorkersSuspectingBlackhole() {
                    self.consecutiveAllQuarantinedTicks += 1
                    if self.consecutiveAllQuarantinedTicks >= 4,
                       self.activeProfile?.autoReconnect == true,
                       let cfg = self.activeOpenSshConfig {
                        self.verifyPoolLivenessAndEscalateIfDead(
                            pool: pool,
                            config: cfg,
                            attemptId: self.connectionAttemptId
                        )
                    }
                } else {
                    self.consecutiveAllQuarantinedTicks = 0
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

    /// Prints the VPS's TCP tuning as `key=value` lines for `VpsTcpTuningState.parse`.
    nonisolated static let vpsTcpStateCommand = #"""
    printf 'cc=%s\n' "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
    printf 'qdisc=%s\n' "$(sysctl -n net.core.default_qdisc 2>/dev/null)"
    printf 'avail=%s\n' "$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null)"
    printf 'rmem=%s\n' "$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null)"
    printf 'wmem=%s\n' "$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null)"
    printf 'kernel=%s\n' "$(uname -r)"
    """#

    /// Loads `tcp_bbr` if needed, refuses with a clear reason when the kernel has no BBR, then
    /// persists fq + bbr and 32 MB TCP buffer maximums (enough for about 1 Gbit/s at 250 ms RTT)
    /// and prints the resulting state. Errors are reported as an `error=` line.
    nonisolated static let vpsEnableBbrCommand = #"""
    SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo -n"
    $SUDO modprobe tcp_bbr >/dev/null 2>&1 || true
    if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        echo "error=this kernel has no BBR (the tcp_bbr module is not available)"
    else
        $SUDO sh -c 'printf "%s\n" "net.core.default_qdisc=fq" "net.ipv4.tcp_congestion_control=bbr" "net.ipv4.tcp_rmem=4096 87380 33554432" "net.ipv4.tcp_wmem=4096 65536 33554432" > /etc/sysctl.d/99-swiftsshvpn-bbr.conf && { mkdir -p /etc/modules-load.d 2>/dev/null; echo tcp_bbr > /etc/modules-load.d/swiftsshvpn-bbr.conf 2>/dev/null; true; } && sysctl -p /etc/sysctl.d/99-swiftsshvpn-bbr.conf >/dev/null' \
            || echo "error=could not write the sysctl settings (needs root or passwordless sudo)"
    fi
    """# + "\n" + vpsTcpStateCommand

    func checkVpsBbr(for profile: VPNProfile) {
        runVpsSshCommand(profile: profile, remoteCmd: Self.vpsTcpStateCommand, isApply: false)
    }

    func enableVpsBbr(for profile: VPNProfile) {
        runVpsSshCommand(profile: profile, remoteCmd: Self.vpsEnableBbrCommand, isApply: true)
    }

    /// Turns the parsed VPS state into the status line shown in the BBR sheet and the log.
    nonisolated static func vpsTcpStatusMessage(state: VpsTcpTuningState, isApply: Bool) -> String {
        if let error = state.error {
            return "BBR not applied: \(error) · now \(state.summary)"
        }
        if isApply {
            return state.isTuned
                ? "VPS BBR enabled: \(state.summary)"
                : "BBR not active after applying: \(state.summary)"
        }
        var message = "VPS TCP: \(state.summary)"
        if !state.isTuned {
            // The available list only names loaded modules; Apply loads tcp_bbr first and
            // reports definitively whether the kernel has it.
            message += state.bbrAvailable ? " (BBR available, not enabled)" : " (BBR module not loaded; Apply BBR will try to load it)"
        }
        return message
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
                let parsed = VpsTcpTuningState.parse(finalOut)
                if finalCode == 0 && parsed.hasData {
                    let msg = Self.vpsTcpStatusMessage(state: parsed, isApply: isApply)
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
    /// `sharesTunnel: false` always gives a separate connection.
    func makeSshTerminalLaunchSpec(for profile: VPNProfile, sharesTunnel: Bool = true) -> SshTerminalLaunchSpec? {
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

        let sockPath: String? = (sharesTunnel && state.isConnected && activeProfile?.id == profile.id)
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
        let knownHostsForJump = [store.knownHostsPath, SshKeyDiscovery.userKnownHostsPath]
        if let jump = JumpHost.structured(profile) {
            let known = SshKeyDiscovery.isHostKnown(hostname: jump.host, port: jump.port, knownHostsFiles: knownHostsForJump)
            let expandedKey = resolvedKeyPath.map { SshConfigParser.expandPath($0) }
            let hop = JumpHost.HopSettings(
                hostKeyChecking: known ? .strict : .acceptNew,
                dialAddress: nil,
                mayUseAskpass: Self.jumpMayUseAskpass(profile: profile, vpsKeyPath: expandedKey,
                                                      secret: store.passphrase(for: profile)),
                identityAgent: profile.identityAgent
            )
            args += JumpHost.sshArguments(for: profile, hop: hop, knownHostsFiles: knownHostsForJump, keepalive: profile.sshKeepalive)
        } else {
            args += JumpHost.sshArguments(for: profile, hop: JumpHost.HopSettings(), knownHostsFiles: knownHostsForJump, keepalive: profile.sshKeepalive)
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
            askpassDir = try? OpenSshTunnelProcess.createAskpassEnv(secret: secret, env: &env, denyHosts: Self.askpassDenyHosts(for: profile))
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

    /// How to open an SFTP session for the file window. It has its own connection, so a large
    /// transfer does not hold up the VPN traffic inside the tunnel's connection.
    func makeSftpLaunch(for profile: VPNProfile) -> SftpLaunch? {
        guard let spec = makeSshTerminalLaunchSpec(for: profile, sharesTunnel: false) else { return nil }
        let keyPath = spec.args.firstIndex(of: "-i").map { spec.args[$0 + 1] }
        let canPrompt = spec.askpassDir != nil || keyPath.map { SshKeyDiscovery.isSecurityKeyFile(path: $0) } ?? false
        var environment: [String: String] = [:]
        for item in spec.environment {
            guard let equals = item.firstIndex(of: "=") else { continue }
            environment[String(item[..<equals])] = String(item[item.index(after: equals)...])
        }
        let askpassDir = spec.askpassDir
        return SftpLaunch(
            executable: spec.executable,
            arguments: SshTerminalLaunchSpec.sftpArgs(fromInteractive: spec.args, canPrompt: canPrompt),
            environment: environment,
            cleanup: {
                if let askpassDir { try? FileManager.default.removeItem(at: askpassDir) }
            }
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
            logs: logBuffer.lines
        )
        if let first = written.first {
            appendLog("[Log] Saved \(event) snapshot -> \(first.path)")
        }
    }

    func currentWorkerMetricSnapshots() -> [WorkerMetricSnapshot] {
        openSshProcesses.enumerated().map { idx, proc in
            let health = openSshPool?.workerHealth(on: proc.socksPort) ?? OpenSshPortPool.WorkerHealth()
            let flows = openSshPool?.activeFlowCount(on: proc.socksPort) ?? 0
            let quarantined = openSshPool?.isQuarantined(proc.socksPort) ?? false
            return WorkerMetricSnapshot(
                id: proc.workerId,
                port: proc.socksPort,
                lifecycle: proc.isRunning ? "ready" : "exited",
                isPrimary: idx == 0,
                startedAt: attemptStartedAt,
                activeFlows: flows,
                dials: health.dials,
                failures: health.failures,
                consecutiveFailures: health.consecutiveFailures,
                quarantined: quarantined,
                lastError: proc.lastErrorLine
            )
        }
    }

    func recordEvent(
        category: EventCategory,
        eventName: String,
        reasonCode: String,
        detail: String = "",
        workerId: UUID? = nil,
        workerPort: UInt16? = nil,
        networkFingerprint: String? = nil,
        retryNumber: Int? = nil
    ) {
        let elapsedMs = UInt64(max(0, Date().timeIntervalSince(attemptStartedAt) * 1000))
        let transportLabel: String = {
            if isLibsshTransportActive { return "cssh" }
            if activeOpenSshConfig != nil { return "openssh" }
            return "none"
        }()
        let event = ConnectionEvent(
            elapsedMs: elapsedMs,
            category: category,
            eventName: eventName,
            reasonCode: reasonCode,
            detail: detail,
            attemptId: connectionAttemptId,
            poolEpoch: poolEpoch,
            workerId: workerId,
            workerPort: workerPort,
            helperRunId: tunnelHelper?.diagnosticsRunId,
            recoveryEpisodeId: recoveryEpisodeId,
            transport: transportLabel,
            profileId: activeProfile?.id,
            vpnState: state.statusText,
            networkFingerprint: networkFingerprint ?? lastPathSnapshot?.summary,
            remoteIP: activeRemoteIP,
            retryNumber: retryNumber,
            killSwitchActive: isReconnecting && (activeProfile?.killSwitch == true || activeProfile?.systemKillSwitch == true)
        )
        eventBuffer.append(event)
        diagnosticEvents = eventBuffer.snapshot()
    }

    /// True when the tunnel stopped working without the user asking: it left `connected` for
    /// `reconnecting` or `error`. Later steps of the same outage start from a non-connected
    /// state, so each outage counts once however many callbacks report it. A user disconnect
    /// (to `disconnected`) is not counted.
    nonisolated static func isUnplannedDisconnect(from old: VPNState, to new: VPNState) -> Bool {
        guard old.isConnected else { return false }
        switch new {
        case .reconnecting, .error: return true
        case .connected, .connecting, .disconnected: return false
        }
    }

    private func noteStateTransition(from old: VPNState) {
        guard Self.isUnplannedDisconnect(from: old, to: state) else { return }
        metricsCollector.incrementDisconnects()
        let kind: String
        if case .error = state { kind = "error" } else { kind = "reconnecting" }
        recordEvent(category: .control, eventName: "tunnel_down", reasonCode: kind, detail: state.statusText)
    }

    /// Opens a recovery episode, or joins the open one when this step continues the same repair
    /// (a pool refresh that escalates to a full reconnect). Returns true when this call opened it.
    @discardableResult
    private func beginRecoveryEpisode(_ kind: String, reason: String) -> Bool {
        guard recoveryEpisodeId == nil else { return false }
        recoveryEpisodeId = UUID()
        recoveryEpisodeStartedAt = Date()
        recoveryEpisodeKind = kind
        recordEvent(category: .control, eventName: "recovery_started", reasonCode: kind, detail: reason)
        return true
    }

    private func endRecoveryEpisode(_ outcome: String) {
        guard recoveryEpisodeId != nil else { return }
        let elapsedMs = Int(Date().timeIntervalSince(recoveryEpisodeStartedAt ?? Date()) * 1000)
        recordEvent(category: .control, eventName: "recovery_ended", reasonCode: outcome, detail: "\(recoveryEpisodeKind) after \(elapsedMs) ms")
        recoveryEpisodeId = nil
        recoveryEpisodeStartedAt = nil
        recoveryEpisodeKind = ""
    }

    /// Counts and records a callback that arrived for a connection attempt, pool or helper run
    /// that has since been replaced, with the identity it carried.
    private func recordStaleCallback(_ kind: String, detail: String, workerId: UUID? = nil, workerPort: UInt16? = nil) {
        metricsCollector.incrementStaleCallbacksIgnored()
        recordEvent(
            category: .control,
            eventName: "stale_callback_ignored",
            reasonCode: kind,
            detail: detail,
            workerId: workerId,
            workerPort: workerPort
        )
    }

    nonisolated static func shortId(_ id: UUID) -> String {
        String(id.uuidString.prefix(8)).lowercased()
    }

    nonisolated static func shortRunId(_ id: String) -> String {
        String(id.prefix(8)).lowercased()
    }

    /// Identifiers and recovery state for support bundles. Holds no credentials.
    func supportRuntimeState() -> SupportBundleRuntimeState {
        SupportBundleRuntimeState(
            attemptId: connectionAttemptId.uuidString,
            helperRunId: tunnelHelper?.diagnosticsRunId,
            systemKillSwitch: tunnelHelper?.systemKillSwitchStatus.description
                ?? (activeProfile?.systemKillSwitch == true ? "no_helper" : "not_requested"),
            poolEpoch: poolEpoch,
            workerGenerations: (openSshPool?.registrationGenerations() ?? [:])
                .map { SupportBundleRuntimeState.WorkerGeneration(port: $0.key, generation: $0.value) }
                .sorted { $0.port < $1.port },
            recoveryEpisodeId: recoveryEpisodeId?.uuidString,
            recoveryEpisodeKind: recoveryEpisodeId == nil ? nil : recoveryEpisodeKind,
            escalationsInWindow: poolEscalationBudget.escalationTimestamps.count,
            maxEscalationsInWindow: poolEscalationBudget.maxEscalationsInWindow,
            escalationWindowSeconds: Int(poolEscalationBudget.windowSeconds),
            isReconnecting: isReconnecting,
            isRefreshingPool: isRefreshingPool
        )
    }

    // MARK: - Command-line control

    var activeProfileID: UUID? { activeProfile?.id }
    var activeProfileName: String? { activeProfile?.name }
    /// True while a failover keeps the previous VPS's tunnel up, with traffic blocked.
    var holdsTunnelForFailover: Bool { isHoldingTunnel }
    /// The log as it is now; `logs` trails it.
    var currentLogLines: [String] { logBuffer.lines }

    func exportSupportBundleData() throws -> Data {
        let endpoint = activeProfile.map { profile -> String in
            let vps = "\(profile.username)@\(profile.hostname):\(profile.port)"
            guard profile.hasJumpHost else { return vps }
            let hop = JumpHost.firstHop(of: profile)
            let kind = JumpHost.structured(profile) != nil ? "jump host" : "-J text"
            return "\(vps) via \(hop.host):\(hop.port) (\(kind))"
        }
        let snapshot = metricsCollector.buildSnapshot(
            bytesSent: bytesSent,
            bytesReceived: bytesReceived,
            workers: currentWorkerMetricSnapshots()
        )
        return try SupportBundleExporter.exportJSON(
            profileName: activeProfile?.name,
            endpoint: endpoint,
            mode: activeProfile?.proxyMode.rawValue,
            utunName: activeUtunName,
            snapshot: snapshot,
            events: eventBuffer.snapshot(),
            logs: logBuffer.lines,
            websiteChecks: websiteCheckResults,
            benchmarks: benchmarkHistory.map { item in
                "\(ISO8601DateFormatter().string(from: item.finishedAt)) \(item.summary)"
            },
            websiteCheckHistory: websiteCheckHistory.map { run in
                run.copyText { ISO8601DateFormatter().string(from: $0) }
            },
            runtime: supportRuntimeState()
        )
    }

    func appendLog(_ text: String) {
        let timestamp = Self.logTimeFormatter.string(from: Date())
        logBuffer.append("[\(timestamp)] \(text)")
        uiUpdates.request()
    }

    func clearLogs() {
        logBuffer.removeAll()
        uiUpdates.flushNow()
    }

    /// Hands waiting log lines and traffic counters to the UI in one go.
    private func publishPendingUiState() {
        if let lines = logBuffer.takeIfChanged() {
            logs = lines
        }
        if let traffic = pendingTraffic {
            pendingTraffic = nil
            if activeConnections != traffic.connections {
                activeConnections = traffic.connections
            }
            if bytesSent != traffic.sent {
                bytesSent = traffic.sent
            }
            if bytesReceived != traffic.received {
                bytesReceived = traffic.received
            }
        }
    }
}

/// Per-task delegate for website checks: blocks redirects (task delegates take precedence
/// over the session's) and keeps the task's timing metrics.
final class WebsiteProbeTaskRecorder: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var metrics: URLSessionTaskMetrics?

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock { self.metrics = metrics }
    }

    /// Stage durations of the last transaction, when the system reported them.
    var stageSummary: String? {
        guard let tx = lock.withLock({ metrics })?.transactionMetrics.last else { return nil }
        func ms(_ a: Date?, _ b: Date?) -> Int? {
            guard let a, let b, b >= a else { return nil }
            return Int(b.timeIntervalSince(a) * 1000)
        }
        return VPNManager.websiteStageSummary(
            dnsMs: ms(tx.domainLookupStartDate, tx.domainLookupEndDate),
            connectMs: ms(tx.connectStartDate, tx.secureConnectionStartDate ?? tx.connectEndDate),
            tlsMs: ms(tx.secureConnectionStartDate, tx.secureConnectionEndDate),
            firstByteMs: ms(tx.requestStartDate, tx.responseStartDate)
        )
    }
}

/// Lets exactly one of several racing callbacks (state change, timeout) finish a measurement.
final class BenchmarkOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Connection errors caused by this Mac's own network state rather than the server.
enum LocalNetworkFault: String, Sendable {
    /// EADDRNOTAVAIL: the source address went away, or a route still holds an address object
    /// macOS replaced, typically while Wi-Fi or a hotspot rejoins.
    case addressNotAvailable = "address_not_available"
    /// ENETUNREACH or ENETDOWN: no route or no interface at all, typically in the seconds
    /// after a wake before the network is back.
    case networkUnreachable = "network_unreachable"
    /// The path monitor saw no physical uplink when the attempt failed, whatever ssh said.
    /// During a dark wake ssh can exit with status 255 and no message at all.
    case noUplink = "no_uplink"
    /// The network changed during the attempt or just before it, so its failure says more
    /// about the network settling than about the server.
    case networkChanging = "network_changing"

    /// Whether the helper should rebuild the VPS bypass route when ssh fails this way.
    ///
    /// EADDRNOTAVAIL while the network is up usually means the VPS route still points at an
    /// address object macOS replaced when the interface rejoined, even though the address looks
    /// the same. ENETUNREACH can mean the VPS route itself went bad while the uplink stayed up.
    /// Rounds 10 and 10b on the Mac: plugging an iPhone in by USB or unplugging it, on an iPhone
    /// hotspot or on home Wi-Fi, and waking from sleep, made every ssh to the VPS fail with
    /// "Network is unreachable" while the default route kept the same interface, gateway and
    /// address, so neither the path monitor nor the helper saw a change. Without a rebuild,
    /// reconnects kept failing for 41 to 110 s, until a manual reconnect or a Wi-Fi change; the
    /// first ssh of a manual reconnect, sent before the helper adds the VPS route, worked at
    /// once. With the rebuild, round 10b recovered each time in 5 to 16 s. Round 12 found the
    /// cause: configd flushing the gateway's ARP entry. The helper now re-adds the route itself
    /// as soon as that happens; this request remains the fallback.
    var asksForRouteRebuild: Bool {
        switch self {
        case .addressNotAvailable, .networkUnreachable: return true
        case .noUplink, .networkChanging: return false
        }
    }

    var logDescription: String {
        switch self {
        case .addressNotAvailable: return "no usable source address"
        case .networkUnreachable: return "network unreachable"
        case .noUplink: return "no network connection"
        case .networkChanging: return "the network changed during the attempt"
        }
    }
}
