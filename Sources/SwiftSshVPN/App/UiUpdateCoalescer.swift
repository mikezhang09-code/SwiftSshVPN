import Foundation

/// Runs `flush` at most once per `interval`, however often `request()` is called.
///
/// Every change to a `@Published` property of `VPNManager` makes SwiftUI re-evaluate every view
/// that observes it, including windows that are closed. Log lines (one main-actor task each)
/// and traffic counters (every 250 ms) used to publish separately, so the app spent 20-30% of
/// a core re-rendering while idle. They now wait here and reach the UI together.
@MainActor
final class UiUpdateCoalescer {
    private let interval: TimeInterval
    private let flush: @MainActor () -> Void
    private var scheduled = false
    private var generation = 0

    init(interval: TimeInterval, flush: @escaping @MainActor () -> Void) {
        self.interval = interval
        self.flush = flush
    }

    /// Asks for a flush within `interval`. Further requests before then are absorbed.
    func request() {
        guard !scheduled else { return }
        scheduled = true
        let mine = generation
        let delay = UInt64(max(0, interval) * 1_000_000_000)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, self.scheduled, self.generation == mine else { return }
            self.scheduled = false
            self.flush()
        }
    }

    /// Flushes at once, for code that needs the UI state current (snapshots, the 1 s tick).
    /// A flush already scheduled is dropped.
    func flushNow() {
        generation &+= 1
        scheduled = false
        flush()
    }
}

/// The newest `capacity` log lines, and whether they changed since the UI last took them.
struct BoundedLogBuffer {
    let capacity: Int
    private(set) var lines: [String] = []
    private(set) var changed = false

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    mutating func append(_ line: String) {
        lines.append(line)
        if lines.count > capacity {
            lines.removeFirst(lines.count - capacity)
        }
        changed = true
    }

    mutating func removeAll() {
        lines.removeAll()
        changed = true
    }

    /// The lines, if they changed since the last call.
    mutating func takeIfChanged() -> [String]? {
        guard changed else { return nil }
        changed = false
        return lines
    }
}
