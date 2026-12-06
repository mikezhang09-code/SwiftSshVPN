import Foundation

enum TunnelWorkerLifecycle: String, Equatable, Sendable {
    case launching
    case ready
    case retiring
    case exited
}

protocol TunnelWorkerHandle: AnyObject, Sendable {
    var workerId: UUID { get }
    var socksPort: UInt16 { get }
    var controlSocketPath: String? { get }
    var isRunning: Bool { get }
    var lastErrorLine: String? { get }
    var onUnexpectedExit: ((Int32) -> Void)? { get set }
    func stop()
}

struct WorkerRegistration: Identifiable, Equatable, Sendable {
    var id: UUID { workerId }
    let workerId: UUID
    let attemptId: UUID
    let poolEpoch: UInt64
    let port: UInt16
    var lifecycle: TunnelWorkerLifecycle
    let isPrimary: Bool
    let startedAt: Date
    var readyAt: Date?
    var exitCode: Int32?
}

/// Coordinates OpenSSH worker lifecycle registrations, exit callback ownership validation,
/// launch-time exit reconciliation, retired worker draining, and pool replacement.
@MainActor
final class TunnelSupervisor {
    enum SupervisorPhase: Equatable, Sendable {
        case idle
        case connecting
        case connected
        case refreshing
        case reconnecting
        case failed(String)
    }

    private(set) var connectionAttemptId = UUID()
    private(set) var poolEpoch: UInt64 = 0
    private(set) var phase: SupervisorPhase = .idle
    private(set) var registrations: [UUID: WorkerRegistration] = [:]
    private(set) var handles: [UUID: any TunnelWorkerHandle] = [:]
    private(set) var respawnsInFlight = 0
    private var retiredHandles: [any TunnelWorkerHandle] = []

    var activeWorkerIds: [UUID] {
        registrations.values
            .filter { $0.lifecycle == .ready }
            .sorted { $0.startedAt < $1.startedAt }
            .map(\.workerId)
    }

    var activeHandles: [any TunnelWorkerHandle] {
        activeWorkerIds.compactMap { handles[$0] }
    }

    var activePorts: [UInt16] {
        activeWorkerIds.compactMap { registrations[$0]?.port }
    }

    func beginAttempt(id: UUID = UUID()) {
        stopAllHandles()
        connectionAttemptId = id
        poolEpoch &+= 1
        respawnsInFlight = 0
        registrations.removeAll()
        phase = .connecting
    }

    func resetToIdle() {
        stopAllHandles()
        connectionAttemptId = UUID()
        poolEpoch &+= 1
        respawnsInFlight = 0
        registrations.removeAll()
        phase = .idle
    }

    func markConnected() {
        phase = .connected
    }

    func markRefreshing() {
        phase = .refreshing
    }

    func markReconnecting() {
        phase = .reconnecting
    }

    func markFailed(_ message: String) {
        stopAllHandles()
        connectionAttemptId = UUID()
        poolEpoch &+= 1
        respawnsInFlight = 0
        registrations.removeAll()
        phase = .failed(message)
    }

    /// Registers a newly created worker handle *before* `start()` runs so any exit occurring
    /// during async bring-up is captured cleanly instead of installing a dead worker.
    @discardableResult
    func registerLaunchingWorker(
        handle: any TunnelWorkerHandle,
        attemptId: UUID,
        epoch: UInt64,
        isPrimary: Bool
    ) -> WorkerRegistration {
        let reg = WorkerRegistration(
            workerId: handle.workerId,
            attemptId: attemptId,
            poolEpoch: epoch,
            port: handle.socksPort,
            lifecycle: .launching,
            isPrimary: isPrimary,
            startedAt: Date(),
            readyAt: nil,
            exitCode: nil
        )
        if attemptId == connectionAttemptId && epoch == poolEpoch {
            registrations[handle.workerId] = reg
            handles[handle.workerId] = handle
        }
        return reg
    }

    func markWorkerReady(workerId: UUID, attemptId: UUID, epoch: UInt64) -> Bool {
        guard attemptId == connectionAttemptId,
              epoch == poolEpoch,
              var reg = registrations[workerId],
              reg.lifecycle == .launching else {
            return false
        }
        if let handle = handles[workerId], !handle.isRunning {
            reg.lifecycle = .exited
            registrations[workerId] = reg
            return false
        }
        reg.lifecycle = .ready
        reg.readyAt = Date()
        registrations[workerId] = reg
        return true
    }

    /// Validates whether an unexpected process-exit callback still owns a live slot in the
    /// current attempt & pool epoch and matches both `workerId` and `port`.
    func handleWorkerExit(
        workerId: UUID,
        attemptId: UUID,
        epoch: UInt64,
        port: UInt16,
        code: Int32
    ) -> WorkerRegistration? {
        guard attemptId == connectionAttemptId,
              epoch == poolEpoch,
              var reg = registrations[workerId],
              reg.port == port,
              reg.lifecycle == .launching || reg.lifecycle == .ready else {
            return nil
        }
        reg.lifecycle = .exited
        reg.exitCode = code
        registrations.removeValue(forKey: workerId)
        handles.removeValue(forKey: workerId)
        return reg
    }

    /// Installs a freshly launched set of workers (used on refresh or reconnect), retiring
    /// previous live workers and returning only accepted running workers alongside genuinely retired handles.
    /// Rejects empty or all-dead replacement sets without disturbing the current live pool.
    func installReplacementPool(
        newHandles: [any TunnelWorkerHandle],
        primaryIndex: Int = 0,
        attemptId: UUID
    ) -> (epoch: UInt64, accepted: [any TunnelWorkerHandle], retired: [any TunnelWorkerHandle])? {
        guard attemptId == connectionAttemptId else { return nil }
        let acceptedHandles = newHandles.filter { $0.isRunning }
        guard !acceptedHandles.isEmpty else { return nil }

        poolEpoch &+= 1
        let newEpoch = poolEpoch
        respawnsInFlight = 0

        let acceptedIds = Set(acceptedHandles.map(\.workerId))
        let previous = Array(handles.values).filter { !acceptedIds.contains($0.workerId) }
        registrations.removeAll()
        handles.removeAll()

        let now = Date()
        for (idx, h) in acceptedHandles.enumerated() {
            registrations[h.workerId] = WorkerRegistration(
                workerId: h.workerId,
                attemptId: attemptId,
                poolEpoch: newEpoch,
                port: h.socksPort,
                lifecycle: .ready,
                isPrimary: idx == primaryIndex,
                startedAt: now,
                readyAt: now,
                exitCode: nil
            )
            handles[h.workerId] = h
        }
        return (newEpoch, acceptedHandles, previous)
    }

    /// Removes any registered workers whose underlying process is no longer running.
    @discardableResult
    func reconcileDeadWorkers() -> [WorkerRegistration] {
        var removed: [WorkerRegistration] = []
        for (id, reg) in registrations where reg.lifecycle == .ready || reg.lifecycle == .launching {
            guard let handle = handles[id], !handle.isRunning else { continue }
            var exited = reg
            exited.lifecycle = .exited
            removed.append(exited)
            registrations.removeValue(forKey: id)
            handles.removeValue(forKey: id)
        }
        return removed
    }

    func incrementRespawnsInFlight() {
        respawnsInFlight += 1
    }

    func decrementRespawnsInFlight(expectedAttemptId: UUID, expectedEpoch: UInt64) {
        guard connectionAttemptId == expectedAttemptId, poolEpoch == expectedEpoch else { return }
        respawnsInFlight = max(0, respawnsInFlight - 1)
    }

    func missingWorkerCount(targetPoolSize: Int) -> Int {
        max(0, targetPoolSize - activeWorkerIds.count - respawnsInFlight)
    }

    /// Retires `handlesToDrain` safely: stops immediately when active flows are zero (or when
    /// force-closing on network failure), otherwise allows a short grace window so in-flight
    /// requests finish before closing the worker processes.
    ///
    /// After `graceSeconds`, workers whose flows still receive bytes (`stillCarryingTraffic`)
    /// keep draining until their flows end or `maxDrainSeconds` pass. A worker on a path that
    /// died receives nothing and is closed at the grace, so its apps reconnect at once through
    /// the fresh workers. `onComplete` gets the flows that were still open when it closed.
    func retireWorkers(
        _ handlesToDrain: [any TunnelWorkerHandle],
        activeFlowCount: @escaping () -> Int,
        graceSeconds: TimeInterval = 2.0,
        maxDrainSeconds: TimeInterval? = nil,
        stillCarryingTraffic: @escaping () -> Bool = { false },
        onComplete: @escaping (Int) -> Void = { _ in }
    ) {
        guard !handlesToDrain.isEmpty else {
            onComplete(0)
            return
        }
        if graceSeconds <= 0 || activeFlowCount() == 0 {
            handlesToDrain.forEach { $0.stop() }
            onComplete(0)
            return
        }
        retiredHandles.append(contentsOf: handlesToDrain)
        let ids = Set(handlesToDrain.map(\.workerId))
        Task { @MainActor [weak self] in
            let start = Date()
            let graceDeadline = start.addingTimeInterval(graceSeconds)
            let hardDeadline = start.addingTimeInterval(max(graceSeconds, maxDrainSeconds ?? graceSeconds))
            while Date() < hardDeadline && activeFlowCount() > 0 {
                if Date() >= graceDeadline && !stillCarryingTraffic() { break }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            guard let self else {
                handlesToDrain.forEach { $0.stop() }
                onComplete(0)
                return
            }
            let remainingFlows = activeFlowCount()
            handlesToDrain.forEach { $0.stop() }
            self.retiredHandles.removeAll { ids.contains($0.workerId) }
            onComplete(remainingFlows)
        }
    }

    private func stopAllHandles() {
        let live = Array(handles.values)
        handles.removeAll()
        live.forEach { $0.stop() }

        let retired = retiredHandles
        retiredHandles.removeAll()
        retired.forEach { $0.stop() }
    }
}

/// Coalesces bursts of `NWPathMonitor`, wake, and helper refresh events into debounced refreshes
/// with a minimum cooldown between pool rebuilds.
struct NetworkPathDebouncer: Equatable, Sendable {
    let debounceSeconds: TimeInterval
    let cooldownSeconds: TimeInterval
    private(set) var lastTriggerAt: Date?

    init(debounceSeconds: TimeInterval = 0.6, cooldownSeconds: TimeInterval = 2.0) {
        self.debounceSeconds = debounceSeconds
        self.cooldownSeconds = cooldownSeconds
    }

    mutating func delayBeforeTrigger(now: Date = Date(), forceImmediate: Bool = false) -> TimeInterval {
        guard let last = lastTriggerAt else {
            return forceImmediate ? 0 : debounceSeconds
        }
        let elapsed = max(0, now.timeIntervalSince(last))
        let cooldownRemaining = max(0, cooldownSeconds - elapsed)
        return forceImmediate ? cooldownRemaining : max(debounceSeconds, cooldownRemaining)
    }

    mutating func markTriggered(at now: Date = Date()) {
        lastTriggerAt = now
    }

    mutating func reset() {
        lastTriggerAt = nil
    }
}
