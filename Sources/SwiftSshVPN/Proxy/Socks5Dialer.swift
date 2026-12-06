import Foundation
import Network
import Darwin

enum Socks5DialFailureKind: String, Equatable, Sendable {
    /// Local loopback connect to the SSH worker failed or the worker dropped before SOCKS handshake completed.
    case localWorkerFailure
    /// Worker returned invalid SOCKS5 framing/greeting.
    case socksProtocolFailure
    /// Remote destination refused/unreachable over a working SSH tunnel (`SOCKS5` reply codes 0x01–0x08).
    case remoteRejection
    /// Timed out waiting for remote connect / SOCKS reply (ambiguous between slow destination and blackholed SSH).
    case timeout
    /// Caller cancelled or flow closed before completion.
    case cancelled

    var penalizesWorker: Bool {
        switch self {
        case .localWorkerFailure, .socksProtocolFailure:
            return true
        case .remoteRejection, .timeout, .cancelled:
            return false
        }
    }

    var shouldRetryAlternateWorker: Bool {
        switch self {
        case .localWorkerFailure, .socksProtocolFailure, .timeout:
            return true
        case .remoteRejection, .cancelled:
            return false
        }
    }
}

enum Socks5DialError: Error, LocalizedError, CustomNSError, Equatable {
    case localWorkerConnectFailed(code: Int, message: String)
    case socksProtocolFailed(message: String)
    case remoteRejected(replyCode: UInt8, message: String)
    case timedOut(message: String)
    case cancelled(message: String)

    static var errorDomain: String { "Socks5Dialer" }

    var errorCode: Int {
        switch self {
        case .localWorkerConnectFailed(let code, _):
            return code
        case .socksProtocolFailed:
            return -4
        case .remoteRejected(let replyCode, _):
            return Int(replyCode)
        case .timedOut:
            return -2
        case .cancelled:
            return -9
        }
    }

    var errorDescription: String? {
        switch self {
        case .localWorkerConnectFailed(_, let msg),
             .socksProtocolFailed(let msg),
             .remoteRejected(_, let msg),
             .timedOut(let msg),
             .cancelled(let msg):
            return msg
        }
    }

    var failureKind: Socks5DialFailureKind {
        switch self {
        case .localWorkerConnectFailed:
            return .localWorkerFailure
        case .socksProtocolFailed:
            return .socksProtocolFailure
        case .remoteRejected:
            return .remoteRejection
        case .timedOut:
            return .timeout
        case .cancelled:
            return .cancelled
        }
    }
}

/// Thread-safe round-robin pool of active OpenSSH `-D` loopback ports.
/// Distributing flows across multiple SSH TCP connections eliminates inter-flow
/// head-of-line blocking when WAN packet loss occurs.
/// One registration of an OpenSSH worker: its SOCKS port and the generation it was registered
/// under. A replacement worker can reuse a port number, so results and load are recorded against
/// both; anything recorded for an older generation is ignored.
struct PoolWorker: Hashable, Sendable {
    let port: UInt16
    let generation: UInt64
}

final class OpenSshPortPool: @unchecked Sendable {
    /// Consecutive failed dials before a worker is set aside for `quarantineSeconds`.
    static let dialFailureThreshold = 3
    /// How long a worker stays deprioritized after tripping the failure threshold.
    static let quarantineSeconds: TimeInterval = 30

    /// Recent dial outcomes for one worker. Active-flow count alone cannot distinguish an idle
    /// worker from a broken one — a worker whose dials all fail looks like the best candidate.
    struct WorkerHealth: Equatable {
        var consecutiveFailures = 0
        var consecutiveTimeouts = 0
        var consecutiveStalls = 0
        var lastFailureAt: Date?
        var dials: UInt64 = 0
        var failures: UInt64 = 0
        var remoteRejections: UInt64 = 0
        /// DNS-over-TCP queries that timed out with no upstream bytes on this worker. Tracked
        /// separately because a slow or unreachable resolver looks identical to a dead worker
        /// from the DNS connection's point of view.
        var dnsStalls: UInt64 = 0
    }

    private let lock = NSLock()
    private var ports: [UInt16]
    private var activeFlows: [UInt16: Int] = [:]
    /// Registration generation per port. A worker replacement may reuse a port number, so leases
    /// only decrement the count for the registration they were taken against.
    private var generations: [UInt16: UInt64] = [:]
    private var health: [UInt16: WorkerHealth] = [:]
    private var nextGeneration: UInt64 = 1
    private var nextIndex = 0
    /// When each port last received upstream bytes (uptime ns), kept for retired ports while
    /// they drain. See `hasRecentActivity(onPorts:withinSeconds:)`.
    private var lastActivityNs: [UInt16: UInt64] = [:]

    init(ports: [UInt16]) {
        self.ports = ports
        for p in ports {
            activeFlows[p] = 0
            health[p] = WorkerHealth()
            generations[p] = nextGeneration
            nextGeneration += 1
        }
    }

    var count: Int {
        lock.withLock { ports.count }
    }

    var allPorts: [UInt16] {
        lock.withLock { ports }
    }

    /// Least-loaded healthy worker, round-robin among equals.
    ///
    /// - Parameter excluded: a worker to skip, used when retrying a dial that just failed.
    /// - Parameter now: injected by tests.
    ///
    /// Quarantined workers are considered only when every candidate is quarantined, so a pool
    /// that is entirely unhealthy still serves traffic rather than failing closed.
    func nextPort(excluding excluded: UInt16? = nil, now: Date = Date()) -> UInt16? {
        lock.withLock { nextPortLocked(excluding: excluded, now: now) }
    }

    /// `nextPort`, with the generation of the worker chosen, read under the same lock.
    func nextWorker(excluding excluded: UInt16? = nil, now: Date = Date()) -> PoolWorker? {
        lock.withLock {
            guard let port = nextPortLocked(excluding: excluded, now: now),
                  let generation = generations[port] else { return nil }
            return PoolWorker(port: port, generation: generation)
        }
    }

    /// Caller must hold `lock`.
    private func nextPortLocked(excluding excluded: UInt16?, now: Date) -> UInt16? {
        let candidates = ports.filter { $0 != excluded }
        guard !candidates.isEmpty else { return nil }
        let healthy = candidates.filter { !isQuarantinedLocked($0, now: now) }
        let usable = healthy.isEmpty ? candidates : healthy

        let count = usable.count
        let start = nextIndex % count
        var bestPort = usable[start]
        var bestPenalty = workerPenaltyLocked(bestPort, now: now)
        var bestLoad = activeFlows[bestPort, default: 0]
        for offset in 1..<count {
            let candidate = usable[(start + offset) % count]
            let penalty = workerPenaltyLocked(candidate, now: now)
            let load = activeFlows[candidate, default: 0]
            if penalty < bestPenalty || (penalty == bestPenalty && load < bestLoad) {
                bestPenalty = penalty
                bestLoad = load
                bestPort = candidate
            }
        }
        nextIndex = (start &+ 1) % count
        return bestPort
    }

    /// `dnsPort`, with the generation of the worker chosen.
    func dnsWorker(excluding excluded: UInt16? = nil, now: Date = Date()) -> PoolWorker? {
        lock.withLock {
            guard let port = dnsPortLocked(excluding: excluded, now: now),
                  let generation = generations[port] else { return nil }
            return PoolWorker(port: port, generation: generation)
        }
    }

    /// Caller must hold `lock`.
    private func workerPenaltyLocked(_ port: UInt16, now: Date) -> Int {
        guard let h = health[port] else { return 0 }
        if let last = h.lastFailureAt, now.timeIntervalSince(last) >= Self.quarantineSeconds {
            return 0
        }
        return (h.consecutiveFailures * 10) + (h.consecutiveStalls * 4) + h.consecutiveTimeouts
    }

    /// Caller must hold `lock`.
    private func isQuarantinedLocked(_ port: UInt16, now: Date) -> Bool {
        guard let h = health[port],
              (h.consecutiveFailures >= Self.dialFailureThreshold || h.consecutiveStalls >= Self.dialFailureThreshold),
              let last = h.lastFailureAt else {
            return false
        }
        return now.timeIntervalSince(last) < Self.quarantineSeconds
    }

    static func classifyDialError(_ error: Error) -> Socks5DialFailureKind {
        if let typed = error as? Socks5DialError {
            return typed.failureKind
        }
        if error is CancellationError {
            return .cancelled
        }
        let ns = error as NSError
        if ns.domain == "Socks5Dialer" {
            if ns.code == -2 { return .timeout }
            if (1...8).contains(ns.code) { return .remoteRejection }
            if ns.code == -3 || ns.code == -4 || ns.code == -5 { return .socksProtocolFailure }
        }
        let lower = error.localizedDescription.lowercased()
        if lower.contains("cancel") { return .cancelled }
        if lower.contains("timed out") || lower.contains("timeout") { return .timeout }
        if lower.contains("remote connect rejected") { return .remoteRejection }
        if lower.contains("greeting failed") || lower.contains("reply version") || lower.contains("reply atyp") {
            return .socksProtocolFailure
        }
        return .localWorkerFailure
    }

    /// The registration generation of `port`, or nil when it is not registered. Pass it back to
    /// the `record*` methods so a result for an old worker cannot land on a newer worker that
    /// reuses the same port number.
    /// Registration generation of every port still tracked, including retired ports that are
    /// draining. For diagnostics.
    func registrationGenerations() -> [UInt16: UInt64] {
        lock.withLock { generations }
    }

    func generation(of port: UInt16) -> UInt64? {
        lock.withLock { ports.contains(port) ? generations[port] : nil }
    }

    /// Caller must hold `lock`. True when no generation was given or it still owns `port`.
    private func generationMatchesLocked(_ port: UInt16, _ generation: UInt64?) -> Bool {
        guard let generation else { return true }
        return ports.contains(port) && generations[port] == generation
    }

    func recordDialSuccess(on port: UInt16, generation: UInt64? = nil) {
        lock.withLock {
            guard generationMatchesLocked(port, generation), var h = health[port] else { return }
            h.dials &+= 1
            h.consecutiveFailures = 0
            h.consecutiveTimeouts = 0
            h.lastFailureAt = nil
            health[port] = h
        }
    }

    /// Records that a post-CONNECT flow received at least one upstream byte, clearing stall suspicion.
    func recordUpstreamProgress(on port: UInt16, generation: UInt64? = nil) {
        lock.withLock {
            guard generationMatchesLocked(port, generation), var h = health[port] else { return }
            h.consecutiveFailures = 0
            h.consecutiveTimeouts = 0
            h.consecutiveStalls = 0
            h.lastFailureAt = nil
            health[port] = h
        }
    }

    /// Records that a connection sent client data after SOCKS5 `CONNECT` succeeded, then stalled
    /// without receiving a single upstream byte (a classic blackholed OpenSSH `-D` worker).
    func recordPostConnectStall(on port: UInt16, now: Date = Date(), generation: UInt64? = nil) {
        lock.withLock {
            guard generationMatchesLocked(port, generation), var h = health[port] else { return }
            h.failures &+= 1
            h.consecutiveStalls += 1
            h.lastFailureAt = now
            health[port] = h
        }
    }

    /// Records a DNS-over-TCP query that timed out without any upstream bytes on `port`.
    ///
    /// A resolver that is slow or unreachable from the VPS produces exactly this signal on a
    /// perfectly healthy worker, so it only counts as a worker stall when an independent signal
    /// already points at the same worker (an unresolved TCP flow stall or dial timeout since
    /// the last upstream progress). Otherwise only the `dnsStalls` metric moves.
    ///
    /// - Returns: `true` when the stall was attributed to the worker.
    @discardableResult
    func recordDnsStall(on port: UInt16, now: Date = Date(), generation: UInt64? = nil) -> Bool {
        lock.withLock {
            guard generationMatchesLocked(port, generation), var h = health[port] else { return false }
            h.dnsStalls &+= 1
            let corroborated = h.consecutiveStalls > 0 || h.consecutiveTimeouts > 0
            if corroborated {
                h.failures &+= 1
                h.consecutiveStalls += 1
                h.lastFailureAt = now
            }
            health[port] = h
            return corroborated
        }
    }

    func recordDialFailure(on port: UInt16, now: Date = Date()) {
        _ = recordDialFailure(on: port, kind: .localWorkerFailure, now: now)
    }

    @discardableResult
    func recordDialFailure(on port: UInt16, error: Error, now: Date = Date(), generation: UInt64? = nil) -> Socks5DialFailureKind {
        let kind = Self.classifyDialError(error)
        return recordDialFailure(on: port, kind: kind, now: now, generation: generation)
    }

    @discardableResult
    func recordDialFailure(
        on port: UInt16,
        kind: Socks5DialFailureKind,
        now: Date = Date(),
        generation: UInt64? = nil
    ) -> Socks5DialFailureKind {
        lock.withLock {
            guard generationMatchesLocked(port, generation), var h = health[port] else { return kind }
            switch kind {
            case .cancelled:
                return kind
            case .remoteRejection:
                h.dials &+= 1
                h.remoteRejections &+= 1
                // A remote rejection proved the SSH worker itself handled the SOCKS request
                // end to end, so none of its earlier failure history still applies. Leaving
                // `lastFailureAt` set would keep an old penalty alive on a working worker.
                h.consecutiveFailures = 0
                h.consecutiveTimeouts = 0
                h.consecutiveStalls = 0
                h.lastFailureAt = nil
            case .timeout:
                h.dials &+= 1
                h.failures &+= 1
                h.consecutiveTimeouts += 1
                h.lastFailureAt = now
            case .localWorkerFailure, .socksProtocolFailure:
                h.dials &+= 1
                h.failures &+= 1
                h.consecutiveFailures += 1
                h.lastFailureAt = now
            }
            health[port] = h
            return kind
        }
    }

    func workerHealth(on port: UInt16) -> WorkerHealth? {
        lock.withLock { health[port] }
    }

    func isQuarantined(_ port: UInt16, now: Date = Date()) -> Bool {
        lock.withLock { isQuarantinedLocked(port, now: now) }
    }

    /// Returns `true` when the pool has at least one worker and every worker is currently
    /// quarantined, indicating an in-band worker/socket failure across the entire pool.
    func areAllWorkersQuarantined(now: Date = Date()) -> Bool {
        lock.withLock {
            !ports.isEmpty && ports.allSatisfy { isQuarantinedLocked($0, now: now) }
        }
    }

    /// Returns `true` when every worker is either quarantined or has accumulated `dialFailureThreshold`
    /// consecutive timeouts/stalls without a healthy response in between.
    func areAllWorkersSuspectingBlackhole(now: Date = Date()) -> Bool {
        lock.withLock {
            !ports.isEmpty && ports.allSatisfy { port in
                isQuarantinedLocked(port, now: now)
                    || ((health[port]?.consecutiveTimeouts ?? 0) + (health[port]?.consecutiveStalls ?? 0)) >= Self.dialFailureThreshold
            }
        }
    }

    /// Chooses a worker for DNS queries by health and load rather than pinning pool index 1.
    /// Quarantined/stalled workers are avoided unless every worker is unhealthy; among equally
    /// healthy idle workers, non-primary indices win tie-breaks away from bulk primary traffic.
    func dnsPort(excluding excluded: UInt16? = nil, now: Date = Date()) -> UInt16? {
        lock.withLock { dnsPortLocked(excluding: excluded, now: now) }
    }

    /// Caller must hold `lock`.
    private func dnsPortLocked(excluding excluded: UInt16?, now: Date) -> UInt16? {
        guard !ports.isEmpty else { return nil }
        let basePool = {
            guard let excluded else { return ports }
            let filtered = ports.filter { $0 != excluded }
            return filtered.isEmpty ? ports : filtered
        }()
        let healthy = basePool.filter { !isQuarantinedLocked($0, now: now) }
        let candidates = healthy.isEmpty ? basePool : healthy
        return candidates.min { lhs, rhs in
            let lhsPenalty = workerPenaltyLocked(lhs, now: now)
            let rhsPenalty = workerPenaltyLocked(rhs, now: now)
            if lhsPenalty != rhsPenalty { return lhsPenalty < rhsPenalty }
            let lhsLoad = activeFlows[lhs, default: 0]
            let rhsLoad = activeFlows[rhs, default: 0]
            if lhsLoad != rhsLoad { return lhsLoad < rhsLoad }
            let lhsFail = health[lhs]?.consecutiveFailures ?? 0
            let rhsFail = health[rhs]?.consecutiveFailures ?? 0
            if lhsFail != rhsFail { return lhsFail < rhsFail }
            let lhsTotalFail = health[lhs]?.failures ?? 0
            let rhsTotalFail = health[rhs]?.failures ?? 0
            if lhsTotalFail != rhsTotalFail { return lhsTotalFail < rhsTotalFail }
            let lhsIdx = ports.firstIndex(of: lhs) ?? 0
            let rhsIdx = ports.firstIndex(of: rhs) ?? 0
            if lhsIdx == 0 && rhsIdx > 0 { return false }
            if rhsIdx == 0 && lhsIdx > 0 { return true }
            return lhsIdx < rhsIdx
        }
    }

    func add(port: UInt16) {
        lock.withLock {
            guard !ports.contains(port) else { return }
            ports.append(port)
            activeFlows[port] = 0
            // A replacement worker starts with a clean record even when it reuses a port number.
            health[port] = WorkerHealth()
            generations[port] = nextGeneration
            nextGeneration += 1
            lastActivityNs.removeValue(forKey: port)
        }
    }

    func remove(port: UInt16) {
        lock.withLock {
            ports.removeAll { $0 == port }
            activeFlows.removeValue(forKey: port)
            health.removeValue(forKey: port)
            generations.removeValue(forKey: port)
            lastActivityNs.removeValue(forKey: port)
            if ports.isEmpty {
                nextIndex = 0
            } else {
                nextIndex %= ports.count
            }
        }
    }

    /// Installs a new set of worker ports. Retired ports leave rotation immediately, but a
    /// retired port that still carries flows keeps its flow count (and generation) until those
    /// leases end, so the retiring worker can be drained by its own load.
    func replaceAll(ports newPorts: [UInt16]) {
        lock.withLock {
            let retiring = ports.filter { !newPorts.contains($0) }
            self.ports = newPorts
            var updated: [UInt16: Int] = [:]
            var updatedGenerations: [UInt16: UInt64] = [:]
            var updatedHealth: [UInt16: WorkerHealth] = [:]
            var updatedActivity: [UInt16: UInt64] = [:]
            for p in retiring {
                if let gen = generations[p], let flows = activeFlows[p], flows > 0 {
                    updated[p] = flows
                    updatedGenerations[p] = gen
                    if let last = lastActivityNs[p] { updatedActivity[p] = last }
                }
            }
            self.lastActivityNs = updatedActivity
            for p in newPorts {
                updated[p] = 0
                updatedHealth[p] = WorkerHealth()
                updatedGenerations[p] = nextGeneration
                nextGeneration += 1
            }
            self.activeFlows = updated
            self.health = updatedHealth
            self.generations = updatedGenerations
            self.nextIndex = 0
        }
    }

    func activeFlowCount(on port: UInt16) -> Int {
        lock.withLock { activeFlows[port, default: 0] }
    }

    /// Total flows still leased on `ports`, including retired ports that are draining.
    func activeFlowCount(onPorts ports: [UInt16]) -> Int {
        lock.withLock { ports.reduce(0) { $0 + activeFlows[$1, default: 0] } }
    }

    /// Counts a flow against `worker` until the returned lease is ended or deallocated. Taken
    /// when the dial starts, so dials in progress count as load and a burst of new flows
    /// spreads across workers. Counts nothing if `worker` is no longer registered.
    func beginFlow(on worker: PoolWorker) -> PoolFlowLease {
        let counted: Bool = lock.withLock {
            guard generations[worker.port] == worker.generation else { return false }
            activeFlows[worker.port, default: 0] += 1
            return true
        }
        return PoolFlowLease(pool: self, port: worker.port, generation: counted ? worker.generation : nil)
    }

    /// Notes that a flow on `worker` received upstream bytes, so its path still works.
    func recordActivity(on worker: PoolWorker, nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.withLock {
            guard generations[worker.port] == worker.generation else { return }
            lastActivityNs[worker.port] = nowNs
        }
    }

    /// True when any of `ports` received upstream bytes in the last `withinSeconds`. Used to
    /// keep retired workers whose path still works until their flows finish.
    func hasRecentActivity(
        onPorts ports: [UInt16],
        withinSeconds: TimeInterval,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        let window = UInt64(max(0, withinSeconds) * 1_000_000_000)
        return lock.withLock {
            ports.contains { port in
                guard let last = lastActivityNs[port] else { return false }
                return nowNs &- last <= window
            }
        }
    }

    /// Counts a flow against `port` until the returned lease is ended or deallocated.
    func beginFlow(on port: UInt16) -> PoolFlowLease {
        let generation: UInt64? = lock.withLock {
            guard let gen = generations[port] else { return nil }
            activeFlows[port, default: 0] += 1
            return gen
        }
        return PoolFlowLease(pool: self, port: port, generation: generation)
    }

    fileprivate func endFlow(on port: UInt16, generation: UInt64) {
        lock.withLock {
            guard generations[port] == generation else { return }
            let remaining = max(0, activeFlows[port, default: 0] - 1)
            if remaining == 0, !ports.contains(port) {
                // Last flow on a retired port: forget it entirely.
                activeFlows.removeValue(forKey: port)
                generations.removeValue(forKey: port)
                lastActivityNs.removeValue(forKey: port)
            } else {
                activeFlows[port] = remaining
            }
        }
    }
}

/// One flow's claim on an OpenSSH worker. `end()` is idempotent and also runs on deinit so
/// abnormal teardown paths cannot leak worker load.
final class PoolFlowLease: @unchecked Sendable {
    private let lock = NSLock()
    private weak var pool: OpenSshPortPool?
    let port: UInt16
    /// Nil when the port was not registered at begin time; such a lease counts nothing.
    private var generation: UInt64?
    private var lastActivityNoticeNs: UInt64 = 0
    /// At most one activity notice per flow per this many nanoseconds.
    static let activityNoticeIntervalNs: UInt64 = 500_000_000

    fileprivate init(pool: OpenSshPortPool, port: UInt16, generation: UInt64?) {
        self.pool = pool
        self.port = port
        self.generation = generation
    }

    /// The worker this lease counts against, or nil once it has ended.
    var worker: PoolWorker? {
        lock.withLock { generation.map { PoolWorker(port: port, generation: $0) } }
    }

    /// Call when the flow receives upstream bytes. Cheap: reaches the pool at most twice a
    /// second per flow.
    func noteUpstreamBytes(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        let worker: PoolWorker? = lock.withLock {
            guard let generation, nowNs &- lastActivityNoticeNs >= Self.activityNoticeIntervalNs else { return nil }
            lastActivityNoticeNs = nowNs
            return PoolWorker(port: port, generation: generation)
        }
        if let worker { pool?.recordActivity(on: worker, nowNs: nowNs) }
    }

    func end() {
        let gen: UInt64? = lock.withLock {
            defer { generation = nil }
            return generation
        }
        guard let gen else { return }
        pool?.endFlow(on: port, generation: gen)
    }

    deinit {
        end()
    }
}

/// Thread-safe swappable holder for the active `libssh2` session so reconnects can atomically
/// swap the backend session without shutting down and rebinding local SOCKS5/HTTP listeners.
final class LibsshSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var session: SocketSession

    init(_ session: SocketSession) {
        self.session = session
    }

    var current: SocketSession {
        lock.withLock { session }
    }

    func replace(with newSession: SocketSession) {
        lock.withLock {
            session = newSession
        }
    }
}

/// Shared tunnel backend abstraction: prefers a pool of OpenSSH `-D` tunnels
/// and falls back to `libssh2` `SocketSession` (via swappable `LibsshSessionBox`) when needed.
enum TunnelTransport: @unchecked Sendable {
    case openSsh(pool: OpenSshPortPool, log: @Sendable (String) -> Void)
    case libssh2(LibsshSessionBox)

    func log(_ message: String) {
        switch self {
        case .openSsh(_, let logger):
            logger(message)
        case .libssh2(let box):
            box.current.log(message)
        }
    }
}

/// Per-worker-queue traffic accumulator that avoids cross-core lock contention on hot packet paths.
final class TrafficShard: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    func add(sent s: UInt64, received r: UInt64) {
        lock.lock()
        sent &+= s
        received &+= r
        lock.unlock()
    }

    func drain() -> (sent: UInt64, received: UInt64) {
        lock.lock()
        let s = sent
        let r = received
        sent = 0
        received = 0
        lock.unlock()
        return (s, r)
    }
}

/// Pool of serial I/O queues sharded across CPU cores so independent proxy flows
/// never contend on a single serial DispatchQueue.
enum ProxyWorkerPool {
    private final class ScratchBox {
        let ptr: UnsafeMutablePointer<UInt8>

        init(capacity: Int) {
            ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        }

        deinit {
            ptr.deallocate()
        }
    }

    private static let scratchKey = DispatchSpecificKey<ScratchBox>()
    private static let shardKey = DispatchSpecificKey<TrafficShard>()
    static let scratchCapacity = 262_144

    private static let workerEntries: [(queue: DispatchQueue, shard: TrafficShard)] = {
        let count = max(4, min(12, ProcessInfo.processInfo.activeProcessorCount))
        return (0..<count).map { idx in
            let q = DispatchQueue(label: "com.swiftsshvpn.proxy.io.\(idx)", qos: .userInitiated)
            let shard = TrafficShard()
            q.setSpecific(key: scratchKey, value: ScratchBox(capacity: scratchCapacity))
            q.setSpecific(key: shardKey, value: shard)
            return (q, shard)
        }
    }()
    private static let lock = NSLock()
    private static var nextIndex = 0

    static var allShards: [TrafficShard] {
        workerEntries.map(\.shard)
    }

    static func nextQueue() -> DispatchQueue {
        let idx = lock.withLock { () -> Int in
            let current = nextIndex
            nextIndex = (nextIndex &+ 1) % workerEntries.count
            return current
        }
        return workerEntries[idx].queue
    }

    static func sharedScratch(for queue: DispatchQueue) -> UnsafeMutablePointer<UInt8>? {
        queue.getSpecific(key: scratchKey)?.ptr
    }

    static func trafficShard(for queue: DispatchQueue) -> TrafficShard? {
        queue.getSpecific(key: shardKey)
    }
}

/// Non-blocking POSIX TCP stream driven by a single pair of `DispatchSource`s on a serial queue.
/// All methods must be invoked on `queue`.
final class PosixStream: @unchecked Sendable {
    let fd: Int32
    let queue: DispatchQueue

    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var readResumed = false
    private var writeResumed = false
    private var closed = false
    private var sourcesStarted = false

    private var outQueue: [UInt8] = []
    private var outOffset = 0
    private var shutdownWriteWhenDrained = false

    var onReadable: ((PosixStream) -> Void)?
    var onDrained: ((PosixStream) -> Void)?
    var onWritableReady: ((PosixStream) -> Void)?
    var onError: ((PosixStream, Int32) -> Void)?
    var onWriteBytes: ((Int) -> Void)?

    var isClosed: Bool { closed }
    var pendingOutboundCount: Int { outQueue.count - outOffset }

    init(fd: Int32, queue: DispatchQueue, socketBufferSize: Int32 = 262_144) {
        self.fd = fd
        self.queue = queue
        Socks5Dialer.configureTcpSocket(fd, bufferSize: socketBufferSize)
    }

    deinit {
        if !closed {
            if !sourcesStarted {
                Darwin.close(fd)
            } else {
                // Ensure libdispatch never releases a suspended (inactive) DispatchSource.
                if let readSource {
                    if !readResumed {
                        readResumed = true
                        readSource.resume()
                    }
                    readSource.cancel()
                    self.readSource = nil
                }
                if let writeSource {
                    if !writeResumed {
                        writeResumed = true
                        writeSource.resume()
                    }
                    writeSource.cancel()
                    self.writeSource = nil
                }
            }
        }
    }

    func startSources(enableRead: Bool = false, enableWrite: Bool = false) {
        guard !closed, !sourcesStarted else { return }
        sourcesStarted = true

        let rSrc = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let wSrc = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)

        rSrc.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            self.onReadable?(self)
        }
        wSrc.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            if let readyHandler = self.onWritableReady {
                self.onWritableReady = nil
                self.setWritingEnabled(false)
                readyHandler(self)
            } else {
                self.flushOutbound()
            }
        }

        final class FdCancelCounter {
            let fd: Int32
            var remaining = 2
            init(fd: Int32) { self.fd = fd }
            func decrement() {
                remaining -= 1
                if remaining == 0 {
                    Darwin.close(fd)
                }
            }
        }
        let cancelCounter = FdCancelCounter(fd: fd)
        let onSourceCancel: () -> Void = {
            cancelCounter.decrement()
        }
        rSrc.setCancelHandler(handler: onSourceCancel)
        wSrc.setCancelHandler(handler: onSourceCancel)

        self.readSource = rSrc
        self.writeSource = wSrc

        if enableRead {
            readResumed = true
            rSrc.resume()
        }
        if enableWrite {
            writeResumed = true
            wSrc.resume()
        }
    }

    func setReadingEnabled(_ enabled: Bool) {
        guard !closed, let readSource else { return }
        if enabled && !readResumed {
            readResumed = true
            readSource.resume()
        } else if !enabled && readResumed {
            readResumed = false
            readSource.suspend()
        }
    }

    private func setWritingEnabled(_ enabled: Bool) {
        guard !closed, let writeSource else { return }
        if enabled && !writeResumed {
            writeResumed = true
            writeSource.resume()
        } else if !enabled && writeResumed {
            writeResumed = false
            writeSource.suspend()
        }
    }

    @discardableResult
    func writeData(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return true }
            return writeBytes(base, count: raw.count)
        }
    }

    @discardableResult
    func writeBytes(_ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return true }
            return writeBytes(base, count: buf.count)
        }
    }

    @discardableResult
    func writeBytes(_ ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        guard !closed else { return false }
        guard count > 0 else { return true }

        if outOffset == outQueue.count {
            var writtenTotal = 0
            while writtenTotal < count {
                let n = Darwin.write(fd, ptr.advanced(by: writtenTotal), count - writtenTotal)
                if n > 0 {
                    writtenTotal += n
                    onWriteBytes?(n)
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    break
                } else {
                    let err = errno != 0 ? errno : EPIPE
                    onError?(self, err)
                    return false
                }
            }
            if writtenTotal < count {
                outQueue.append(contentsOf: UnsafeBufferPointer(start: ptr.advanced(by: writtenTotal), count: count - writtenTotal))
                setWritingEnabled(true)
            }
            return true
        }

        outQueue.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
        setWritingEnabled(true)
        return true
    }

    private func flushOutbound() {
        while outOffset < outQueue.count {
            let remaining = outQueue.count - outOffset
            let n = outQueue.withUnsafeBufferPointer { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return Darwin.write(fd, base.advanced(by: outOffset), remaining)
            }
            if n > 0 {
                outOffset += n
                onWriteBytes?(n)
            } else if n < 0 && errno == EINTR {
                continue
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                return
            } else {
                let err = errno != 0 ? errno : EPIPE
                onError?(self, err)
                return
            }
        }

        outQueue.removeAll(keepingCapacity: outQueue.capacity <= 262_144)
        outOffset = 0
        setWritingEnabled(false)
        if shutdownWriteWhenDrained {
            shutdownWriteWhenDrained = false
            Darwin.shutdown(fd, SHUT_WR)
        }
        onDrained?(self)
    }

    func shutdownWrite() {
        guard !closed else { return }
        if outOffset == outQueue.count {
            Darwin.shutdown(fd, SHUT_WR)
        } else {
            shutdownWriteWhenDrained = true
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        onReadable = nil
        onDrained = nil
        onWritableReady = nil
        onError = nil
        onWriteBytes = nil
        outQueue.removeAll(keepingCapacity: false)
        outOffset = 0

        if !sourcesStarted {
            Darwin.close(fd)
            return
        }

        if let readSource {
            if !readResumed {
                readResumed = true
                readSource.resume()
            }
            readSource.cancel()
            self.readSource = nil
        }
        if let writeSource {
            if !writeResumed {
                writeResumed = true
                writeSource.resume()
            }
            writeSource.cancel()
            self.writeSource = nil
        }
    }
}

/// Full-duplex zero-copy-friendly splice between two `PosixStream`s on the same serial queue.
final class PosixRelay: @unchecked Sendable {
    private static let readBufferSize = 131_072
    private static let highWaterMark = 512 * 1024

    private let client: PosixStream
    private let upstream: PosixStream
    private let onBytes: (Int, Int) -> Void
    private let onClose: () -> Void
    private let scratch: UnsafeMutablePointer<UInt8>
    private let ownsScratch: Bool

    private var clientEOF = false
    private var upstreamEOF = false
    private var closed = false

    init(
        client: PosixStream,
        upstream: PosixStream,
        onBytes: @escaping (Int, Int) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.client = client
        self.upstream = upstream
        self.onBytes = onBytes
        self.onClose = onClose
        if let pooled = ProxyWorkerPool.sharedScratch(for: client.queue) {
            self.scratch = pooled
            self.ownsScratch = false
        } else {
            self.scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: PosixRelay.readBufferSize)
            self.ownsScratch = true
        }
    }

    deinit {
        if ownsScratch {
            scratch.deallocate()
        }
    }

    func start() {
        client.onReadable = { [weak self] _ in
            self?.pump(fromClient: true)
        }
        upstream.onReadable = { [weak self] _ in
            self?.pump(fromClient: false)
        }
        upstream.onDrained = { [weak self] _ in
            guard let self, !self.closed else { return }
            if !self.clientEOF {
                self.client.setReadingEnabled(true)
            }
            self.finishIfDrained()
        }
        client.onDrained = { [weak self] _ in
            guard let self, !self.closed else { return }
            if !self.upstreamEOF {
                self.upstream.setReadingEnabled(true)
            }
            self.finishIfDrained()
        }
        client.onError = { [weak self] _, _ in
            self?.close()
        }
        upstream.onError = { [weak self] _, _ in
            self?.close()
        }

        client.setReadingEnabled(true)
        upstream.setReadingEnabled(true)
    }

    private func pump(fromClient: Bool) {
        guard !closed else { return }
        let src = fromClient ? client : upstream
        let dst = fromClient ? upstream : client

        if dst.pendingOutboundCount >= PosixRelay.highWaterMark {
            src.setReadingEnabled(false)
            return
        }

        for _ in 0..<4 {
            let n = Darwin.read(src.fd, scratch, PosixRelay.readBufferSize)
            if n > 0 {
                if fromClient {
                    onBytes(n, 0)
                } else {
                    onBytes(0, n)
                }
                guard dst.writeBytes(scratch, count: n) else {
                    close()
                    return
                }
                if dst.pendingOutboundCount >= PosixRelay.highWaterMark {
                    src.setReadingEnabled(false)
                    return
                }
            } else if n == 0 {
                src.setReadingEnabled(false)
                if fromClient {
                    clientEOF = true
                } else {
                    upstreamEOF = true
                }
                dst.shutdownWrite()
                finishIfDrained()
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                if errno == EINTR {
                    continue
                }
                close()
                return
            }
        }
    }

    private func finishIfDrained() {
        if clientEOF && upstreamEOF
            && client.pendingOutboundCount == 0
            && upstream.pendingOutboundCount == 0 {
            close()
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        client.close()
        upstream.close()
        onClose()
    }
}

/// Shared SOCKS5 client dialer (both `PosixStream` fast path and `NWConnection` probe).
enum Socks5Dialer {
    static func configureTcpSocket(_ fd: Int32, bufferSize: Int32 = 262_144) {
        _ = Darwin.fcntl(fd, F_SETFL, Darwin.fcntl(fd, F_GETFL) | O_NONBLOCK)
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var buf = bufferSize
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
    }

    static func createLoopbackListener(port: UInt16, backlog: Int32 = 512) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "Socks5Dialer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Failed to create TCP listener socket"])
        }

        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.fcntl(fd, F_SETFL, Darwin.fcntl(fd, F_GETFL) | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: "Socks5Dialer", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to bind 127.0.0.1:\(port) (\(String(cString: strerror(err))))"])
        }

        guard Darwin.listen(fd, backlog) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: "Socks5Dialer", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "listen() failed on 127.0.0.1:\(port) (\(String(cString: strerror(err))))"])
        }

        return fd
    }

    /// Dials an upstream SOCKS5 server on `127.0.0.1:<socksPort>` using a non-blocking `PosixStream`
    /// on `queue`, pipelining the greeting and CONNECT request in a single write.
    /// Must be called on `queue`, and `completion` runs on `queue`.
    @discardableResult
    static func dialPosix(
        to host: String,
        port: Int,
        viaSocksPort socksPort: UInt16,
        queue: DispatchQueue,
        timeoutSeconds: Double = 10.0,
        completion: @escaping (Result<(PosixStream, Data), Error>) -> Void
    ) -> PosixStream? {
        guard let req = buildConnectPacket(host: host, port: port) else {
            completion(.failure(Socks5DialError.socksProtocolFailed(message: "Invalid target \(host):\(port)")))
            return nil
        }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            completion(.failure(Socks5DialError.localWorkerConnectFailed(code: Int(errno), message: "socket() failed")))
            return nil
        }

        let stream = PosixStream(fd: fd, queue: queue)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = socksPort.bigEndian

        let connectRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectRes != 0 && errno != EINPROGRESS {
            let err = errno
            stream.close()
            completion(.failure(Socks5DialError.localWorkerConnectFailed(code: Int(err), message: "connect failed: \(String(cString: strerror(err)))")))
            return nil
        }

        var finished = false
        var rxBuffer: [UInt8] = []
        var greetingConsumed = false
        let timer = DispatchSource.makeTimerSource(queue: queue)

        func finish(_ result: Result<(PosixStream, Data), Error>) {
            guard !finished else { return }
            finished = true
            timer.cancel()
            stream.onWritableReady = nil
            stream.onReadable = nil
            stream.onError = nil
            switch result {
            case .success:
                stream.setReadingEnabled(false)
                completion(result)
            case .failure:
                stream.close()
                completion(result)
            }
        }

        timer.schedule(deadline: .now() + timeoutSeconds)
        timer.setEventHandler {
            finish(.failure(Socks5DialError.timedOut(message: "SOCKS5 connect to \(host):\(port) timed out")))
        }
        timer.resume()

        stream.onError = { _, err in
            finish(.failure(Socks5DialError.localWorkerConnectFailed(code: Int(err), message: "SOCKS5 upstream error: \(String(cString: strerror(err)))")))
        }

        func parseReplyBuffer() {
            if !greetingConsumed {
                guard rxBuffer.count >= 2 else { return }
                guard rxBuffer[0] == 0x05, rxBuffer[1] == 0x00 else {
                    finish(.failure(Socks5DialError.socksProtocolFailed(message: "SOCKS5 greeting failed")))
                    return
                }
                rxBuffer.removeFirst(2)
                greetingConsumed = true
            }

            guard rxBuffer.count >= 5 else { return }
            guard rxBuffer[0] == 0x05 else {
                finish(.failure(Socks5DialError.socksProtocolFailed(message: "Invalid SOCKS5 reply version \(rxBuffer[0])")))
                return
            }
            guard rxBuffer[1] == 0x00 else {
                let code = rxBuffer[1]
                finish(.failure(Socks5DialError.remoteRejected(replyCode: code, message: "SOCKS5 remote connect rejected (code \(code))")))
                return
            }

            let needed: Int
            switch rxBuffer[3] {
            case 0x01: needed = 10
            case 0x04: needed = 22
            case 0x03: needed = 5 + Int(rxBuffer[4]) + 2
            default:
                finish(.failure(Socks5DialError.socksProtocolFailed(message: "Unknown SOCKS5 reply ATYP \(rxBuffer[3])")))
                return
            }
            guard rxBuffer.count >= needed else { return }

            let leftover = rxBuffer.count > needed ? Data(rxBuffer[needed...]) : Data()
            finish(.success((stream, leftover)))
        }

        stream.onReadable = { s in
            var buf = [UInt8](repeating: 0, count: 1024)
            while !finished {
                let n = Darwin.recv(s.fd, &buf, buf.count, 0)
                if n > 0 {
                    rxBuffer.append(contentsOf: buf[0..<n])
                    parseReplyBuffer()
                } else if n == 0 {
                    finish(.failure(Socks5DialError.localWorkerConnectFailed(code: -6, message: "Unexpected EOF during SOCKS5 handshake")))
                    return
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        return
                    }
                    if errno == EINTR {
                        continue
                    }
                    let err = errno
                    finish(.failure(Socks5DialError.localWorkerConnectFailed(code: Int(err), message: "recv failed: \(String(cString: strerror(err)))")))
                    return
                }
            }
        }

        stream.onWritableReady = { s in
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            if Darwin.getsockopt(s.fd, SOL_SOCKET, SO_ERROR, &soError, &len) != 0 || soError != 0 {
                let err = soError != 0 ? soError : errno
                finish(.failure(Socks5DialError.localWorkerConnectFailed(code: Int(err), message: "SOCKS5 upstream connect failed: \(String(cString: strerror(err)))")))
                return
            }

            // Pipeline SOCKS5 greeting [5, 1, 0] + CONNECT request in one write.
            var combined = Data(capacity: 3 + req.count)
            combined.append(contentsOf: [0x05, 0x01, 0x00])
            combined.append(req)
            if s.writeData(combined) {
                s.setReadingEnabled(true)
            }
        }

        stream.startSources(enableRead: false, enableWrite: true)
        return stream
    }

    static func lowLatencyTcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: nil, tcp: tcp)
    }

    static func openStream(
        to host: String,
        port: Int,
        viaSocksPort socksPort: UInt16,
        queue: DispatchQueue,
        timeoutSeconds: Double = 10.0
    ) async throws -> (NWConnection, Data) {
        guard let nwPort = NWEndpoint.Port(rawValue: socksPort) else {
            throw NSError(domain: "Socks5Dialer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid upstream port \(socksPort)"])
        }

        let conn = NWConnection(host: .ipv4(.loopback), port: nwPort, using: lowLatencyTcpParameters())

        final class DialState: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var rxBuffer = Data()
        }

        let state = DialState()
        return try await withCheckedThrowingContinuation { cont in
            // The handshake steps below run on `queue` from Network framework callbacks, so each
            // one is concurrently executed and must be `@Sendable`. They capture only `conn`,
            // `state` and the continuation.
            let complete: @Sendable (Result<(NWConnection, Data), Error>) -> Void = { result in
                let shouldResume = state.lock.withLock { () -> Bool in
                    if state.finished { return false }
                    state.finished = true
                    return true
                }
                guard shouldResume else { return }
                switch result {
                case .success(let pair):
                    cont.resume(returning: pair)
                case .failure(let err):
                    conn.stateUpdateHandler = nil
                    conn.cancel()
                    cont.resume(throwing: err)
                }
            }

            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                complete(.failure(Socks5DialError.timedOut(message: "SOCKS5 connect to \(host):\(port) timed out")))
            }

            @Sendable func fail(_ error: Socks5DialError) {
                complete(.failure(error))
            }

            @Sendable func readAtLeast(_ minBytes: Int, then: @escaping @Sendable () -> Void) {
                let enough = state.lock.withLock { state.rxBuffer.count >= minBytes }
                if enough {
                    then()
                    return
                }
                conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        state.lock.withLock { state.rxBuffer.append(data) }
                        readAtLeast(minBytes, then: then)
                    } else if let error {
                        fail(.localWorkerConnectFailed(code: -1, message: error.localizedDescription))
                    } else if isComplete {
                        fail(.localWorkerConnectFailed(code: -6, message: "Unexpected EOF during SOCKS5 handshake"))
                    } else {
                        readAtLeast(minBytes, then: then)
                    }
                }
            }

            @Sendable func readConnectReply() {
                readAtLeast(5) {
                    let b = state.lock.withLock { [UInt8](state.rxBuffer) }
                    guard b[0] == 0x05 else {
                        fail(.socksProtocolFailed(message: "Invalid SOCKS5 reply version \(b[0])"))
                        return
                    }
                    guard b[1] == 0x00 else {
                        fail(.remoteRejected(replyCode: b[1], message: "SOCKS5 remote connect rejected (code \(b[1]))"))
                        return
                    }
                    let needed: Int
                    switch b[3] {
                    case 0x01: needed = 10
                    case 0x04: needed = 22
                    case 0x03: needed = 5 + Int(b[4]) + 2
                    default:
                        fail(.socksProtocolFailed(message: "Unknown SOCKS5 reply ATYP \(b[3])"))
                        return
                    }
                    readAtLeast(needed) {
                        let leftover = state.lock.withLock { () -> Data in
                            state.rxBuffer.removeFirst(needed)
                            let rest = state.rxBuffer
                            state.rxBuffer.removeAll(keepingCapacity: false)
                            return rest
                        }
                        conn.stateUpdateHandler = nil
                        complete(.success((conn, leftover)))
                    }
                }
            }

            conn.stateUpdateHandler = { connState in
                switch connState {
                case .ready:
                    guard let req = buildConnectPacket(host: host, port: port) else {
                        fail(.socksProtocolFailed(message: "Invalid target \(host):\(port)"))
                        return
                    }
                    var combined = Data([0x05, 0x01, 0x00])
                    combined.append(req)
                    conn.send(content: combined, completion: .contentProcessed { error in
                        if let error {
                            fail(.localWorkerConnectFailed(code: -1, message: error.localizedDescription))
                            return
                        }
                        readAtLeast(2) {
                            let greeting = state.lock.withLock {
                                let pair = Array(state.rxBuffer.prefix(2))
                                state.rxBuffer.removeFirst(2)
                                return pair
                            }
                            guard greeting[0] == 0x05, greeting[1] == 0x00 else {
                                fail(.socksProtocolFailed(message: "SOCKS5 greeting failed"))
                                return
                            }
                            readConnectReply()
                        }
                    })
                case .failed(let err):
                    fail(.localWorkerConnectFailed(code: -1, message: err.localizedDescription))
                case .cancelled:
                    fail(.cancelled(message: "SOCKS5 upstream connection cancelled"))
                default:
                    break
                }
            }

            conn.start(queue: queue)
        }
    }

    static func buildConnectPacket(host: String, port: Int) -> Data? {
        guard port > 0, port <= 65535 else { return nil }
        var packet = Data([0x05, 0x01, 0x00])

        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            packet.append(0x01)
            withUnsafeBytes(of: ipv4) { packet.append(contentsOf: $0) }
        } else {
            var ipv6 = in6_addr()
            if inet_pton(AF_INET6, host, &ipv6) == 1 {
                packet.append(0x04)
                withUnsafeBytes(of: ipv6) { packet.append(contentsOf: $0) }
            } else {
                let hostData = Data(host.utf8)
                guard !hostData.isEmpty, hostData.count <= 255 else { return nil }
                packet.append(0x03)
                packet.append(UInt8(hostData.count))
                packet.append(hostData)
            }
        }

        let p = UInt16(port)
        packet.append(UInt8(p >> 8))
        packet.append(UInt8(p & 0xff))
        return packet
    }
}
