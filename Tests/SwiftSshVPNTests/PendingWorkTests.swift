import XCTest
@testable import SwiftSshVPN

final class PendingWorkTests: XCTestCase {
    func testWaitingEndsWhenTheWorkEnds() async {
        let work = PendingWork()
        XCTAssertTrue(work.isIdle)
        work.begin()
        work.begin()
        XCTAssertFalse(work.isIdle)
        let started = Date()
        Task.detached {
            try? await Task.sleep(nanoseconds: 100_000_000)
            work.end()
            work.end()
        }
        let done = await work.waitUntilIdle(timeout: 5, pollEvery: 0.01)
        XCTAssertTrue(done)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testWaitingGivesUpAtTheTimeout() async {
        let work = PendingWork()
        work.begin()
        let done = await work.waitUntilIdle(timeout: 0.1, pollEvery: 0.01)
        XCTAssertFalse(done)
        work.end()
        work.end() // an extra end is ignored
        XCTAssertTrue(work.isIdle)
        work.begin()
        XCTAssertFalse(work.isIdle)
    }

    func testAConnectWaitsLongEnoughForAStop() {
        // A stop normally takes well under a second; a helper that hangs must not hold a
        // connect for long.
        XCTAssertGreaterThanOrEqual(VPNManager.previousTunnelStopWaitSeconds, 3)
        XCTAssertLessThanOrEqual(VPNManager.previousTunnelStopWaitSeconds, 10)
    }
}
