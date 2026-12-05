import XCTest
@testable import SwiftSshVPN

/// Sprint 11: the idle app spent 20-30% CPU re-rendering hidden windows, one SwiftUI update per
/// log line and per 250 ms traffic tick. Updates now reach the UI at most once a second.
@MainActor
final class UiUpdateCoalescerTests: XCTestCase {
    func testManyRequestsGiveOneFlush() async throws {
        var flushes = 0
        let coalescer = UiUpdateCoalescer(interval: 0.1) { flushes += 1 }
        for _ in 0..<500 { coalescer.request() }
        XCTAssertEqual(flushes, 0, "nothing reaches the UI before the interval")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(flushes, 1)

        coalescer.request()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(flushes, 2, "a later request gets its own flush")
    }

    func testFlushNowReplacesTheScheduledFlush() async throws {
        var flushes = 0
        let coalescer = UiUpdateCoalescer(interval: 0.1) { flushes += 1 }
        coalescer.request()
        coalescer.flushNow()
        XCTAssertEqual(flushes, 1)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(flushes, 1, "the flush scheduled before flushNow does not run as well")
    }

    func testLogBufferKeepsTheNewestLinesAndReportsChanges() {
        var buffer = BoundedLogBuffer(capacity: 3)
        XCTAssertNil(buffer.takeIfChanged())
        for i in 1...5 { buffer.append("line \(i)") }
        XCTAssertEqual(buffer.lines, ["line 3", "line 4", "line 5"])
        XCTAssertEqual(buffer.takeIfChanged(), ["line 3", "line 4", "line 5"])
        XCTAssertNil(buffer.takeIfChanged(), "unchanged lines are not published again")
        buffer.removeAll()
        XCTAssertEqual(buffer.takeIfChanged(), [])
    }
}
