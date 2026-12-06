import XCTest
import Combine
@testable import SwiftSshVPN

/// Round 11b: with the VPN idle and the main window closed, most of the app's CPU went to the
/// menu bar icon being redrawn and the closed window's views being rebuilt once a second.
@MainActor
final class IdleUiUpdateTests: XCTestCase {
    func testConnectionIndicatorPublishesOnlyWhenConnectedFlips() {
        let indicator = ConnectionIndicator()
        var changes = 0
        let subscription = indicator.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }

        indicator.update(isConnected: false)
        XCTAssertEqual(changes, 0, "no change, no update")
        indicator.update(isConnected: true)
        XCTAssertTrue(indicator.isConnected)
        for _ in 0..<10 { indicator.update(isConnected: true) }
        XCTAssertEqual(changes, 1, "repeated values do not redraw the icon")
        indicator.update(isConnected: false)
        XCTAssertFalse(indicator.isConnected)
        XCTAssertEqual(changes, 2)
    }

    func testClosingDropsTheContentAndShowingBringsItBack() {
        XCTAssertFalse(WindowOpenState.next(current: true, signal: .willClose))
        XCTAssertTrue(WindowOpenState.next(current: false, signal: .changed(isVisible: true)))
        XCTAssertTrue(WindowOpenState.next(current: true, signal: .changed(isVisible: true)))
    }

    func testANotVisibleWindowIsNotTakenForAClosedOne() {
        // Minimized, hidden or ordered out without closing: keep whatever the gate had.
        XCTAssertTrue(WindowOpenState.next(current: true, signal: .changed(isVisible: false)))
        XCTAssertFalse(WindowOpenState.next(current: false, signal: .changed(isVisible: false)))
    }

    func testTheAppBodyDoesNotObserveTheManager() throws {
        // The App must hold the manager as a plain reference so its updates do not rebuild the
        // scenes; only the icon label observes, and only the connection indicator.
        let source = try String(contentsOf: Self.sourceURL("App/SwiftSshVPNApp.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("@StateObject private var vpn"))
        XCTAssertFalse(source.contains("@ObservedObject private var vpn"))
        XCTAssertTrue(source.contains("MenuBarIconLabel(indicator: vpn.connectionIndicator)"))
        XCTAssertTrue(source.contains("WindowVisibilityGate {"))
    }

    private static func sourceURL(_ relative: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/SwiftSshVPN")
            .appendingPathComponent(relative)
    }
}
