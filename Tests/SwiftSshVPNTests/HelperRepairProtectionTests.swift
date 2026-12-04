import XCTest
import HelperAuthorization
@testable import SwiftSshVPN

/// The helper-only repair must not stop the old run until the system kill switch is
/// confirmed, and must never act on a connection that has moved on.
@MainActor
final class HelperRepairProtectionTests: XCTestCase {
    private final class Script {
        var outcomes: [KillSwitchConfirmation]
        var confirmCalls = 0
        var unconfirmed: [(String, Int)] = []
        var sleeps: [Double] = []
        /// The repair stays current for this many `isCurrent` checks; nil means always.
        var currentChecksLeft: Int?

        init(_ outcomes: [KillSwitchConfirmation], currentChecks: Int? = nil) {
            self.outcomes = outcomes
            self.currentChecksLeft = currentChecks
        }

        func confirm() -> KillSwitchConfirmation {
            confirmCalls += 1
            return outcomes.isEmpty ? .failed("helper timed out") : outcomes.removeFirst()
        }

        func isCurrent() -> Bool {
            guard let left = currentChecksLeft else { return true }
            currentChecksLeft = left - 1
            return left > 0
        }
    }

    private func gate(_ script: Script, required: Bool = true) async -> VPNManager.HelperRepairGate {
        await VPNManager.gateHelperRepair(
            protectionRequired: required,
            confirm: { script.confirm() },
            isCurrent: { script.isCurrent() },
            onUnconfirmed: { reason, attempt in script.unconfirmed.append((reason, attempt)) },
            sleep: { seconds in script.sleeps.append(seconds) }
        )
    }

    func testRepairWaitsForProtectionAfterAFailedActivation() async {
        let script = Script([.failed("pfctl -e failed"), .failed("helper timed out"), .confirmed])
        let result = await gate(script)
        XCTAssertEqual(result, .proceed)
        XCTAssertEqual(script.confirmCalls, 3)
        XCTAssertEqual(script.unconfirmed.map { $0.1 }, [1, 2])
        XCTAssertEqual(script.unconfirmed.first?.0, "pfctl -e failed")
        XCTAssertEqual(script.sleeps, [1, 2])
    }

    func testRepairNeverProceedsWhileActivationKeepsTimingOut() async {
        // Every request times out. The repair keeps waiting (traffic blocked) until the user
        // disconnects, then gives up without touching the helper.
        let script = Script([], currentChecks: 12)
        let result = await gate(script)
        XCTAssertEqual(result, .stale)
        XCTAssertGreaterThan(script.confirmCalls, 3)
        XCTAssertEqual(script.sleeps.prefix(5), [1, 2, 4, 8, 8])
    }

    func testRepairHandsProtectionToTheReplacementWhenTheOldRunLostOwnership() async {
        let script = Script([.notOwner("Kill switch change refused: run r1 does not own protection")])
        let result = await gate(script)
        XCTAssertEqual(result, .protectedStart)
        XCTAssertTrue(script.unconfirmed.isEmpty)
    }

    func testStaleRepairTouchesNothing() async {
        // A disconnect or a newer attempt before the repair starts.
        let before = Script([.confirmed], currentChecks: 0)
        let first = await gate(before)
        XCTAssertEqual(first, .stale)
        XCTAssertEqual(before.confirmCalls, 0)

        // A newer run took over while the request was out: even a confirmation is stale.
        let during = Script([.confirmed], currentChecks: 1)
        let second = await gate(during)
        XCTAssertEqual(second, .stale)
        XCTAssertEqual(during.confirmCalls, 1)

        // The connection moved on while the repair waited between attempts.
        let waiting = Script([.failed("helper timed out"), .confirmed], currentChecks: 2)
        let third = await gate(waiting)
        XCTAssertEqual(third, .stale)
        XCTAssertEqual(waiting.confirmCalls, 1)
    }

    func testRepairWithoutTheSystemKillSwitchSkipsConfirmation() async {
        let script = Script([.failed("unused")])
        let result = await gate(script, required: false)
        XCTAssertEqual(result, .proceed)
        XCTAssertEqual(script.confirmCalls, 0)
    }

    func testRetryDelayDoublesUpToEightSeconds() {
        XCTAssertEqual((1...6).map { VPNManager.helperRepairRetryDelay(attempt: $0) }, [1, 2, 4, 8, 8, 8])
    }

    func testKillSwitchAnswersSeparateLostOwnershipFromRetryableFailures() {
        XCTAssertEqual(TunnelHelperClient.killSwitchConfirmation(from: HelperControlResponse(ok: true, runId: "r1", status: "blocking")), .confirmed)
        XCTAssertEqual(
            TunnelHelperClient.killSwitchConfirmation(from: HelperControlResponse(
                ok: false,
                error: "Kill switch change refused: run r1 does not own protection",
                runId: "r1",
                status: HelperStatus.superseded
            )),
            .notOwner("Kill switch change refused: run r1 does not own protection")
        )
        XCTAssertEqual(
            TunnelHelperClient.killSwitchConfirmation(from: HelperControlResponse(ok: false, error: "pfctl -e failed", runId: "r1")),
            .failed("pfctl -e failed")
        )
    }
}
