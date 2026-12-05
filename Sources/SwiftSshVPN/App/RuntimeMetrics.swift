import Foundation

enum EventCategory: String, Codable, CaseIterable, Sendable {
    case sshPath = "ssh_path"
    case openSshProcess = "openssh_process"
    case cssh = "cssh"
    case pool = "pool"
    case proxy = "proxy"
    case helper = "helper_hev"
    case control = "control"
}

struct ConnectionEvent: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let elapsedMs: UInt64
    let category: EventCategory
    let eventName: String
    let reasonCode: String
    let detail: String
    let attemptId: UUID
    let poolEpoch: UInt64
    let workerId: UUID?
    let workerPort: UInt16?
    let helperRunId: String?
    /// Groups the events of one coordinated repair (see `VPNManager.recoveryEpisodeId`).
    let recoveryEpisodeId: UUID?
    let transport: String
    let profileId: UUID?
    let vpnState: String
    let networkFingerprint: String?
    let remoteIP: String?
    let retryNumber: Int?
    let killSwitchActive: Bool

    init(
        timestamp: Date = Date(),
        elapsedMs: UInt64 = 0,
        category: EventCategory,
        eventName: String,
        reasonCode: String,
        detail: String = "",
        attemptId: UUID,
        poolEpoch: UInt64 = 0,
        workerId: UUID? = nil,
        workerPort: UInt16? = nil,
        helperRunId: String? = nil,
        recoveryEpisodeId: UUID? = nil,
        transport: String = "unknown",
        profileId: UUID? = nil,
        vpnState: String = "",
        networkFingerprint: String? = nil,
        remoteIP: String? = nil,
        retryNumber: Int? = nil,
        killSwitchActive: Bool = false
    ) {
        self.id = UUID()
        self.timestamp = timestamp
        self.elapsedMs = elapsedMs
        self.category = category
        self.eventName = eventName
        self.reasonCode = reasonCode
        self.detail = Self.redactSensitiveTokens(detail)
        self.attemptId = attemptId
        self.poolEpoch = poolEpoch
        self.workerId = workerId
        self.workerPort = workerPort
        self.helperRunId = helperRunId
        self.recoveryEpisodeId = recoveryEpisodeId
        self.transport = transport
        self.profileId = profileId
        self.vpnState = vpnState
        self.networkFingerprint = networkFingerprint
        self.remoteIP = remoteIP
        self.retryNumber = retryNumber
        self.killSwitchActive = killSwitchActive
    }

    static func redactSensitiveTokens(_ text: String) -> String {
        var result = text
        let patterns = [
            ("SSH_ASKPASS_SECRET=[^\\s]+", "SSH_ASKPASS_SECRET=<redacted>"),
            ("password[=:]\\s*[^\\s,;]+", "password=<redacted>"),
            ("passphrase[=:]\\s*[^\\s,;]+", "passphrase=<redacted>")
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: replacement)
            }
        }
        return result
    }
}

final class EventRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let lock = NSLock()
    private var storage: [ConnectionEvent] = []

    init(capacity: Int = 500) {
        self.capacity = max(1, capacity)
    }

    func append(_ event: ConnectionEvent) {
        lock.withLock {
            storage.append(event)
            if storage.count > capacity {
                storage.removeFirst(storage.count - capacity)
            }
        }
    }

    func snapshot() -> [ConnectionEvent] {
        lock.withLock { storage }
    }

    func clear() {
        lock.withLock {
            storage.removeAll(keepingCapacity: true)
        }
    }
}

struct WorkerMetricSnapshot: Identifiable, Equatable, Sendable {
    let id: UUID
    let port: UInt16
    let lifecycle: String
    let isPrimary: Bool
    let startedAt: Date
    let activeFlows: Int
    let dials: UInt64
    let failures: UInt64
    let consecutiveFailures: Int
    let quarantined: Bool
    let lastError: String?
}

struct DnsResolverMetricSnapshot: Identifiable, Equatable, Sendable {
    var id: String { server }
    let server: String
    let queries: UInt64
    let failures: UInt64
    let consecutiveFailures: Int
    let ewmaLatencyMs: Double
}

struct RuntimeMetricsSnapshot: Equatable, Sendable {
    static let empty = RuntimeMetricsSnapshot()

    var disconnects: UInt64 = 0
    var reconnectAttempts: UInt64 = 0
    var successfulRecoveries: UInt64 = 0
    var staleCallbacksIgnored: UInt64 = 0
    var flowsClosedOnRefresh: UInt64 = 0
    var workerQuarantines: UInt64 = 0
    var crossWorkerRetries: UInt64 = 0

    var dnsQueries: UInt64 = 0
    var dnsCacheHits: UInt64 = 0
    var dnsTimeouts: UInt64 = 0
    var dnsRetries: UInt64 = 0
    /// A resolver connection failed (dial, EOF, write or read error), per attempt.
    var dnsUpstreamFailures: UInt64 = 0
    /// Queries refused by the forwarder's limits.
    var dnsOverloads: UInt64 = 0
    /// Queries ended locally (server stopping, kill switch reset).
    var dnsCancelled: UInt64 = 0
    /// Queries answered by policy (kill switch SERVFAIL, IPv6 DNS blocking).
    var dnsPolicyBlocks: UInt64 = 0
    /// Clients answered SERVFAIL because forwarding failed or the forwarder was overloaded.
    var dnsServfails: UInt64 = 0
    /// Forwards that reached their deadline without an answer.
    var dnsDeadlineExpired: UInt64 = 0
    /// Replies too large for the client's UDP limit, sent truncated (TC set) so it retries over TCP.
    var dnsTruncatedReplies: UInt64 = 0
    /// DNS queries answered SERVFAIL because the kill switch was blocking (also in dnsPolicyBlocks).
    var dnsKillSwitchAnswers: UInt64 = 0
    /// udpgw frames dropped because too many bytes already waited for the worker.
    var udpRelayQueueDrops: UInt64 = 0
    /// Datagrams from hev larger than the relay's receive buffer, dropped.
    var udpTruncatedDatagrams: UInt64 = 0
    /// UDP associations hev opened, in total and while the kill switch was blocking.
    var udpAssociations: UInt64 = 0
    var udpAssociationsWhileBlocked: UInt64 = 0
    /// UDP associations open at the last sample, and the most open at once since connecting.
    var udpAssociationsOpen: Int = 0
    var udpAssociationsPeak: Int = 0
    /// When that peak was reached, and whether the kill switch was blocking then.
    var udpAssociationsPeakAt: Date?
    var udpAssociationsPeakWhileBlocked = false
    /// Datagrams to a port other than 53 that were dropped (no UDP relay, or the kill switch).
    var udpNonDnsDropped: UInt64 = 0
    /// Associations the server ended once every DNS query on them had its answer, instead of
    /// waiting out their lifetime.
    var udpAssociationsEndedAfterAnswer: UInt64 = 0
    /// Distinct questions waiting for an answer at the last sample.
    var dnsPendingQuestions: Int = 0
    /// How long the oldest of them had waited, in milliseconds.
    var dnsOldestPendingMs: UInt64 = 0

    var bytesSent: UInt64 = 0
    var bytesReceived: UInt64 = 0
    var udpBytesSent: UInt64 = 0
    var udpBytesReceived: UInt64 = 0

    var workers: [WorkerMetricSnapshot] = []
    var dnsResolvers: [DnsResolverMetricSnapshot] = []
}

/// Thread-safe accumulator updated off the main thread by proxy/DNS/pool hot paths and sampled periodically.
final class RuntimeMetricsCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var disconnects: UInt64 = 0
    private var reconnectAttempts: UInt64 = 0
    private var successfulRecoveries: UInt64 = 0
    private var staleCallbacksIgnored: UInt64 = 0
    private var flowsClosedOnRefresh: UInt64 = 0
    private var workerQuarantines: UInt64 = 0
    private var crossWorkerRetries: UInt64 = 0

    private var dnsQueries: UInt64 = 0
    private var dnsCacheHits: UInt64 = 0
    private var dnsTimeouts: UInt64 = 0
    private var dnsRetries: UInt64 = 0
    private var dnsUpstreamFailures: UInt64 = 0
    private var dnsOverloads: UInt64 = 0
    private var dnsCancelled: UInt64 = 0
    private var dnsPolicyBlocks: UInt64 = 0
    private var dnsServfails: UInt64 = 0
    private var dnsDeadlineExpired: UInt64 = 0
    private var dnsTruncatedReplies: UInt64 = 0
    private var dnsKillSwitchAnswers: UInt64 = 0
    private var udpRelayQueueDrops: UInt64 = 0
    private var udpTruncatedDatagrams: UInt64 = 0
    private var udpAssociations: UInt64 = 0
    private var udpAssociationsWhileBlocked: UInt64 = 0
    private var udpAssociationsOpen: Int = 0
    private var udpAssociationsPeak: Int = 0
    private var udpAssociationsPeakAt: Date?
    private var udpAssociationsPeakWhileBlocked = false
    private var udpNonDnsDropped: UInt64 = 0
    private var udpAssociationsEndedAfterAnswer: UInt64 = 0
    private var dnsPendingQuestions: Int = 0
    private var dnsOldestPendingMs: UInt64 = 0
    private var udpBytesSent: UInt64 = 0
    private var udpBytesReceived: UInt64 = 0
    private var dnsResolvers: [DnsResolverMetricSnapshot] = []

    func incrementDisconnects() { lock.withLock { disconnects &+= 1 } }
    func incrementReconnectAttempts() { lock.withLock { reconnectAttempts &+= 1 } }
    func incrementSuccessfulRecoveries() { lock.withLock { successfulRecoveries &+= 1 } }
    func incrementStaleCallbacksIgnored() { lock.withLock { staleCallbacksIgnored &+= 1 } }
    func addFlowsClosedOnRefresh(_ count: UInt64) { lock.withLock { flowsClosedOnRefresh &+= count } }
    func incrementWorkerQuarantines() { lock.withLock { workerQuarantines &+= 1 } }
    func incrementCrossWorkerRetries() { lock.withLock { crossWorkerRetries &+= 1 } }

    func recordDnsQuery(cacheHit: Bool) {
        lock.withLock {
            dnsQueries &+= 1
            if cacheHit { dnsCacheHits &+= 1 }
        }
    }

    func recordDnsTimeout() { lock.withLock { dnsTimeouts &+= 1 } }
    func recordDnsRetry() { lock.withLock { dnsRetries &+= 1 } }
    func recordDnsUpstreamFailure() { lock.withLock { dnsUpstreamFailures &+= 1 } }
    func recordDnsOverload() { lock.withLock { dnsOverloads &+= 1 } }
    func recordDnsCancelled() { lock.withLock { dnsCancelled &+= 1 } }
    func recordDnsPolicyBlock() { lock.withLock { dnsPolicyBlocks &+= 1 } }
    func recordDnsServfail() { lock.withLock { dnsServfails &+= 1 } }
    func recordDnsDeadlineExpired() { lock.withLock { dnsDeadlineExpired &+= 1 } }
    func recordDnsTruncatedReply() { lock.withLock { dnsTruncatedReplies &+= 1 } }
    func recordDnsKillSwitchAnswer() { lock.withLock { dnsKillSwitchAnswers &+= 1 } }
    func recordUdpNonDnsDropped() { lock.withLock { udpNonDnsDropped &+= 1 } }
    func recordUdpAssociationEndedAfterAnswer() { lock.withLock { udpAssociationsEndedAfterAnswer &+= 1 } }

    func recordUdpRelayQueueDrop() { lock.withLock { udpRelayQueueDrops &+= 1 } }
    func recordUdpTruncatedDatagram() { lock.withLock { udpTruncatedDatagrams &+= 1 } }

    /// A new peak is worth a log line each time it reaches another multiple of this.
    static let udpAssociationsPeakLogStep = 100

    /// Returns the number open when this association sets a new peak that is a multiple of
    /// `udpAssociationsPeakLogStep`, so the caller can log when it happened; nil otherwise.
    @discardableResult
    func recordUdpAssociationOpened(whileBlocked: Bool, now: Date = Date()) -> Int? {
        lock.withLock {
            udpAssociations &+= 1
            if whileBlocked { udpAssociationsWhileBlocked &+= 1 }
            udpAssociationsOpen += 1
            guard udpAssociationsOpen > udpAssociationsPeak else { return nil }
            udpAssociationsPeak = udpAssociationsOpen
            udpAssociationsPeakAt = now
            udpAssociationsPeakWhileBlocked = whileBlocked
            return udpAssociationsPeak % Self.udpAssociationsPeakLogStep == 0 ? udpAssociationsPeak : nil
        }
    }

    func recordUdpAssociationClosed() {
        lock.withLock { udpAssociationsOpen = max(0, udpAssociationsOpen - 1) }
    }

    func updateDnsPending(questions: Int, oldestWaitMs: UInt64) {
        lock.withLock {
            dnsPendingQuestions = questions
            dnsOldestPendingMs = oldestWaitMs
        }
    }

    func addUdpBytes(sent: UInt64, received: UInt64) {
        lock.withLock {
            udpBytesSent &+= sent
            udpBytesReceived &+= received
        }
    }

    func updateDnsResolverSnapshots(_ snapshots: [DnsResolverMetricSnapshot]) {
        lock.withLock {
            dnsResolvers = snapshots
        }
    }

    func buildSnapshot(
        bytesSent: UInt64,
        bytesReceived: UInt64,
        workers: [WorkerMetricSnapshot]
    ) -> RuntimeMetricsSnapshot {
        lock.withLock {
            RuntimeMetricsSnapshot(
                disconnects: disconnects,
                reconnectAttempts: reconnectAttempts,
                successfulRecoveries: successfulRecoveries,
                staleCallbacksIgnored: staleCallbacksIgnored,
                flowsClosedOnRefresh: flowsClosedOnRefresh,
                workerQuarantines: workerQuarantines,
                crossWorkerRetries: crossWorkerRetries,
                dnsQueries: dnsQueries,
                dnsCacheHits: dnsCacheHits,
                dnsTimeouts: dnsTimeouts,
                dnsRetries: dnsRetries,
                dnsUpstreamFailures: dnsUpstreamFailures,
                dnsOverloads: dnsOverloads,
                dnsCancelled: dnsCancelled,
                dnsPolicyBlocks: dnsPolicyBlocks,
                dnsServfails: dnsServfails,
                dnsDeadlineExpired: dnsDeadlineExpired,
                dnsTruncatedReplies: dnsTruncatedReplies,
                dnsKillSwitchAnswers: dnsKillSwitchAnswers,
                udpRelayQueueDrops: udpRelayQueueDrops,
                udpTruncatedDatagrams: udpTruncatedDatagrams,
                udpAssociations: udpAssociations,
                udpAssociationsWhileBlocked: udpAssociationsWhileBlocked,
                udpAssociationsOpen: udpAssociationsOpen,
                udpAssociationsPeak: udpAssociationsPeak,
                udpAssociationsPeakAt: udpAssociationsPeakAt,
                udpAssociationsPeakWhileBlocked: udpAssociationsPeakWhileBlocked,
                udpNonDnsDropped: udpNonDnsDropped,
                udpAssociationsEndedAfterAnswer: udpAssociationsEndedAfterAnswer,
                dnsPendingQuestions: dnsPendingQuestions,
                dnsOldestPendingMs: dnsOldestPendingMs,
                bytesSent: bytesSent,
                bytesReceived: bytesReceived,
                udpBytesSent: udpBytesSent,
                udpBytesReceived: udpBytesReceived,
                workers: workers,
                dnsResolvers: dnsResolvers
            )
        }
    }

    func reset() {
        lock.withLock {
            disconnects = 0
            reconnectAttempts = 0
            successfulRecoveries = 0
            staleCallbacksIgnored = 0
            flowsClosedOnRefresh = 0
            workerQuarantines = 0
            crossWorkerRetries = 0
            dnsQueries = 0
            dnsCacheHits = 0
            dnsTimeouts = 0
            dnsRetries = 0
            dnsUpstreamFailures = 0
            dnsOverloads = 0
            dnsCancelled = 0
            dnsPolicyBlocks = 0
            dnsServfails = 0
            dnsDeadlineExpired = 0
            dnsTruncatedReplies = 0
            dnsKillSwitchAnswers = 0
            udpRelayQueueDrops = 0
            udpTruncatedDatagrams = 0
            udpAssociations = 0
            udpAssociationsWhileBlocked = 0
            udpAssociationsPeak = udpAssociationsOpen
            udpAssociationsPeakAt = nil
            udpAssociationsPeakWhileBlocked = false
            udpNonDnsDropped = 0
            udpAssociationsEndedAfterAnswer = 0
            dnsPendingQuestions = 0
            dnsOldestPendingMs = 0
            udpBytesSent = 0
            udpBytesReceived = 0
            dnsResolvers = []
        }
    }
}

enum OpenSshErrorClassifier {
    static func classify(stderr: String) -> String {
        let lower = stderr.lowercased()
        if lower.contains("permission denied") || lower.contains("authentication failed") {
            return "auth_failed"
        }
        if lower.contains("host key verification failed") || lower.contains("remote host identification has changed") {
            return "host_key_failed"
        }
        if lower.contains("can't assign requested address") {
            return "address_not_available"
        }
        if lower.contains("network is unreachable") || lower.contains("no route to host") {
            return "network_unreachable"
        }
        if lower.contains("connection refused") {
            return "connection_refused"
        }
        if lower.contains("timed out") || lower.contains("operation timed out") {
            return "connection_timed_out"
        }
        if lower.contains("port forwarding failed") || lower.contains("could not request local forwarding") {
            return "port_forward_failed"
        }
        if lower.contains("connection closed by remote") || lower.contains("broken pipe") {
            return "remote_closed"
        }
        return "unexpected_exit"
    }
}

/// TCP tuning reported by the VPS (`VPNManager.vpsTcpStateCommand`). Only the SSH connection
/// between the Mac and the VPS sees loss, so its congestion control sets throughput on long or
/// lossy paths.
struct VpsTcpTuningState: Equatable, Sendable {
    var congestionControl: String?
    var qdisc: String?
    var available: [String] = []
    var rmemMax: Int?
    var wmemMax: Int?
    var kernel: String?
    var error: String?

    var isTuned: Bool { congestionControl == "bbr" && qdisc == "fq" }
    var bbrAvailable: Bool { available.contains("bbr") }
    var hasData: Bool { congestionControl != nil || error != nil }

    static func parse(_ output: String) -> VpsTcpTuningState {
        var state = VpsTcpTuningState()
        func nonEmpty(_ s: Substring) -> String? {
            let t = s.trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil : t
        }
        func maxField(_ s: Substring) -> Int? {
            s.split(whereSeparator: { $0 == " " || $0 == "\t" }).last.flatMap { Int($0) }
        }
        for line in output.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq]
            let value = line[line.index(after: eq)...]
            switch key {
            case "cc": state.congestionControl = nonEmpty(value)
            case "qdisc": state.qdisc = nonEmpty(value)
            case "avail": state.available = value.split(separator: " ").map(String.init)
            case "rmem": state.rmemMax = maxField(value)
            case "wmem": state.wmemMax = maxField(value)
            case "kernel": state.kernel = nonEmpty(value)
            case "error": state.error = nonEmpty(value)
            default: break
            }
        }
        return state
    }

    var summary: String {
        func mb(_ v: Int?) -> String { v.map { "\($0 / 1_048_576) MB" } ?? "?" }
        var parts = ["\(congestionControl ?? "?") + \(qdisc ?? "?")"]
        if !available.isEmpty { parts.append("available: \(available.joined(separator: " "))") }
        parts.append("TCP buffer max \(mb(rmemMax)) rx / \(mb(wmemMax)) tx")
        if let kernel { parts.append("kernel \(kernel)") }
        return parts.joined(separator: " · ")
    }
}

/// One run of the Diagnostics throughput benchmark. Runs over the SOCKS tunnel when the VPN
/// is up and over the system network otherwise, so the two can be compared directly.
struct ThroughputBenchmarkResult: Identifiable, Equatable, Sendable {
    let id: UUID
    let finishedAt: Date
    /// Short route label, e.g. "VPN tunnel (My VPS)" or "Direct (system network)".
    let path: String
    let egressIP: String?
    /// Cloudflare data center that served the test (from `/cdn-cgi/trace`).
    let colo: String?
    /// Best round-trip time of a small request on a warm connection, over all rounds.
    let latencyMs: Int?
    /// Median over the rounds.
    let downloadMbps: Double?
    /// Median over the rounds.
    let uploadMbps: Double?
    let error: String?
    /// Per-round values, so the spread is visible (single runs vary widely on lossy paths).
    var downloadSamplesMbps: [Double] = []
    var uploadSamplesMbps: [Double] = []
    /// Best time to open a stream through the tunnel (SOCKS CONNECT to the test host): the
    /// SSH round trip plus the VPS's connect. Nil when not measured (VPN off).
    var tunnelOpenMs: Int? = nil
    /// Best plain TCP connect time to the VPS's SSH port over the physical network: the
    /// network round trip with no tunnel involved. Nil when not measured (VPN off).
    var vpsRoundTripMs: Int? = nil

    var summary: String {
        func mbps(_ v: Double?, _ samples: [Double]) -> String {
            guard let v else { return "n/a" }
            var text = String(format: "%.1f Mbps", v)
            if samples.count > 1, let lo = samples.min(), let hi = samples.max() {
                text += String(format: " (%.1f–%.1f)", lo, hi)
            }
            return text
        }
        var latency = "latency \(latencyMs.map { "\($0) ms" } ?? "n/a")"
        var latencyDetail: [String] = []
        if let tunnelOpenMs { latencyDetail.append("tunnel open \(tunnelOpenMs) ms") }
        if let vpsRoundTripMs { latencyDetail.append("VPS RTT \(vpsRoundTripMs) ms") }
        if !latencyDetail.isEmpty {
            latency += " (\(latencyDetail.joined(separator: ", ")))"
        }
        var parts = [
            path,
            "egress \(egressIP ?? "n/a")\(colo.map { " (\($0))" } ?? "")",
            latency,
            "down \(mbps(downloadMbps, downloadSamplesMbps))",
            "up \(mbps(uploadMbps, uploadSamplesMbps))"
        ]
        if let error { parts.append("error: \(error)") }
        return parts.joined(separator: " · ")
    }

    /// Time the tunnel adds on top of the network round trip to the VPS. Opening a tunnel stream
    /// costs one round trip through SSH plus the VPS's own connect (about 1 ms to a nearby
    /// Cloudflare site), so this stays near zero unless SSH or the local proxy adds delay.
    /// Single samples are noisy, so small negative values just mean "no measurable overhead".
    var tunnelOverheadMs: Int? {
        guard let tunnelOpenMs, let vpsRoundTripMs else { return nil }
        return tunnelOpenMs - vpsRoundTripMs
    }

    /// One log line explaining where the latency comes from, or nil when the VPN was off.
    var latencyBreakdown: String? {
        guard let tunnelOpenMs, let vpsRoundTripMs, let overhead = tunnelOverheadMs else { return nil }
        let verdict: String
        if overhead <= 15 {
            verdict = "the tunnel adds no measurable delay; latency is the network distance to the VPS"
        } else {
            verdict = "the tunnel adds \(overhead) ms beyond the network round trip (SSH or local proxy delay)"
        }
        return "Network round trip to the VPS \(vpsRoundTripMs) ms, opening a tunnel stream \(tunnelOpenMs) ms: \(verdict)"
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }
}

struct WebsiteCheckResult: Identifiable, Codable, Equatable, Sendable {
    enum Status: String, Codable, Equatable, Sendable {
        case pending
        case reachable
        case failed
    }

    /// The part of a website check that failed, so a tunnel problem can be told apart from a
    /// site's own DNS, TLS or HTTP error.
    enum Stage: String, Codable, Equatable, Sendable {
        case dns
        case connect
        case tls
        case timeout
        /// The SOCKS tunnel itself (handshake or remote connect through SSH).
        case tunnel
        case http

        var label: String {
            switch self {
            case .dns: return "DNS failed"
            case .connect: return "Connect failed"
            case .tls: return "TLS failed"
            case .timeout: return "Timed out"
            case .tunnel: return "Tunnel failed"
            case .http: return "HTTP failed"
            }
        }
    }

    var id: String { host }
    let host: String
    let label: String
    var status: Status
    var httpStatusCode: Int?
    var latencyMs: Int?
    var detail: String
    var failedStage: Stage? = nil

    /// Plain-text results for the clipboard: a summary line, then one line per site.
    static func copyText(_ results: [WebsiteCheckResult], path: String) -> String {
        let reachable = results.filter { $0.status == .reachable }.count
        var lines = ["Website checks · \(path) · \(reachable)/\(results.count) reachable"]
        for item in results {
            let mark: String
            switch item.status {
            case .reachable: mark = "OK  "
            case .failed: mark = "FAIL"
            case .pending: mark = "... "
            }
            lines.append("\(mark)  \(item.host)  \(item.detail)")
        }
        return lines.joined(separator: "\n")
    }
}

/// One completed "Test Websites" run, kept so runs over different routes (VPN, exit node,
/// direct) can be copied and compared together.
struct WebsiteCheckRun: Identifiable, Equatable, Sendable {
    let id: UUID
    let finishedAt: Date
    let path: String
    let results: [WebsiteCheckResult]

    func copyText(timeLabel: (Date) -> String) -> String {
        "\(timeLabel(finishedAt)) \(WebsiteCheckResult.copyText(results, path: path))"
    }

    /// All runs for the clipboard, newest first, separated by a blank line.
    static func copyText(_ runs: [WebsiteCheckRun], timeLabel: (Date) -> String) -> String {
        runs.map { $0.copyText(timeLabel: timeLabel) }.joined(separator: "\n\n")
    }
}

/// Identifiers and recovery state at export time, so a support bundle can be matched to helper
/// logs and the repair that was running. Contains no credentials.
struct SupportBundleRuntimeState: Codable, Equatable, Sendable {
    struct WorkerGeneration: Codable, Equatable, Sendable {
        let port: UInt16
        let generation: UInt64
    }

    let attemptId: String
    let helperRunId: String?
    /// The client's view of the PF kill switch (`SystemKillSwitchStatus`).
    let systemKillSwitch: String
    let poolEpoch: UInt64
    let workerGenerations: [WorkerGeneration]
    let recoveryEpisodeId: String?
    let recoveryEpisodeKind: String?
    let escalationsInWindow: Int
    let maxEscalationsInWindow: Int
    let escalationWindowSeconds: Int
    let isReconnecting: Bool
    let isRefreshingPool: Bool
}

struct SupportBundleExporter {
    static func exportJSON(
        profileName: String?,
        endpoint: String?,
        mode: String?,
        utunName: String?,
        snapshot: RuntimeMetricsSnapshot,
        events: [ConnectionEvent],
        logs: [String],
        websiteChecks: [WebsiteCheckResult] = [],
        benchmarks: [String] = [],
        websiteCheckHistory: [String] = [],
        runtime: SupportBundleRuntimeState? = nil,
        build: String = BuildInfo.commit
    ) throws -> Data {
        struct BundlePayload: Encodable {
            let exportedAt: Date
            let build: String
            let profileName: String
            let endpoint: String
            let mode: String
            let utunName: String
            let runtime: SupportBundleRuntimeState?
            let counters: [String: UInt64]
            let websiteChecks: [WebsiteCheckResult]
            let benchmarks: [String]
            let websiteCheckHistory: [String]
            let events: [ConnectionEvent]
            let recentLogs: [String]
        }

        let sanitizedLogs = logs.map { ConnectionEvent.redactSensitiveTokens($0) }
        let payload = BundlePayload(
            exportedAt: Date(),
            build: build,
            profileName: profileName ?? "none",
            endpoint: endpoint ?? "none",
            mode: mode ?? "none",
            utunName: utunName ?? "none",
            runtime: runtime,
            counters: [
                "disconnects": snapshot.disconnects,
                "reconnectAttempts": snapshot.reconnectAttempts,
                "successfulRecoveries": snapshot.successfulRecoveries,
                "staleCallbacksIgnored": snapshot.staleCallbacksIgnored,
                "flowsClosedOnRefresh": snapshot.flowsClosedOnRefresh,
                "workerQuarantines": snapshot.workerQuarantines,
                "crossWorkerRetries": snapshot.crossWorkerRetries,
                "dnsQueries": snapshot.dnsQueries,
                "dnsCacheHits": snapshot.dnsCacheHits,
                "dnsTimeouts": snapshot.dnsTimeouts,
                "dnsRetries": snapshot.dnsRetries,
                "dnsUpstreamFailures": snapshot.dnsUpstreamFailures,
                "dnsOverloads": snapshot.dnsOverloads,
                "dnsCancelled": snapshot.dnsCancelled,
                "dnsPolicyBlocks": snapshot.dnsPolicyBlocks,
                "dnsServfails": snapshot.dnsServfails,
                "dnsDeadlineExpired": snapshot.dnsDeadlineExpired,
                "dnsTruncatedReplies": snapshot.dnsTruncatedReplies,
                "dnsKillSwitchAnswers": snapshot.dnsKillSwitchAnswers,
                "udpRelayQueueDrops": snapshot.udpRelayQueueDrops,
                "udpTruncatedDatagrams": snapshot.udpTruncatedDatagrams,
                "udpAssociations": snapshot.udpAssociations,
                "udpAssociationsWhileBlocked": snapshot.udpAssociationsWhileBlocked,
                "udpAssociationsOpen": UInt64(snapshot.udpAssociationsOpen),
                "udpAssociationsPeak": UInt64(snapshot.udpAssociationsPeak),
                "udpAssociationsPeakAtUnix": UInt64(max(0, snapshot.udpAssociationsPeakAt?.timeIntervalSince1970 ?? 0)),
                "udpAssociationsPeakWhileBlocked": snapshot.udpAssociationsPeakWhileBlocked ? 1 : 0,
                "udpNonDnsDropped": snapshot.udpNonDnsDropped,
                "udpAssociationsEndedAfterAnswer": snapshot.udpAssociationsEndedAfterAnswer,
                "dnsPendingQuestions": UInt64(snapshot.dnsPendingQuestions),
                "dnsOldestPendingMs": snapshot.dnsOldestPendingMs,
                "bytesSent": snapshot.bytesSent,
                "bytesReceived": snapshot.bytesReceived,
                "udpBytesSent": snapshot.udpBytesSent,
                "udpBytesReceived": snapshot.udpBytesReceived
            ],
            websiteChecks: websiteChecks,
            benchmarks: benchmarks.map { ConnectionEvent.redactSensitiveTokens($0) },
            websiteCheckHistory: websiteCheckHistory.map { ConnectionEvent.redactSensitiveTokens($0) },
            events: events,
            recentLogs: sanitizedLogs
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }
}
