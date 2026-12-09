import Foundation

/// Counts work running on other threads, such as helper stop requests, so that later work can
/// wait for it.
final class PendingWork: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func begin() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func end() {
        lock.lock()
        count = max(0, count - 1)
        lock.unlock()
    }

    var isIdle: Bool {
        lock.lock()
        defer { lock.unlock() }
        return count == 0
    }

    /// False when `timeout` passed first.
    func waitUntilIdle(timeout: TimeInterval, pollEvery: TimeInterval = 0.05) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !isIdle {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: UInt64(pollEvery * 1_000_000_000))
        }
        return true
    }
}
