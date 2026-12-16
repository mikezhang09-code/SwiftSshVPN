import XCTest
@testable import SwiftSshVPN

/// A profile with Use as VPN off is for the SSH terminal and file transfer only: it is never
/// connected as a VPN or proxy, and failover skips it.
final class SshOnlyProfileTests: XCTestCase {
    private func profile(_ name: String, vpn: Bool = true) -> VPNProfile {
        var p = VPNProfile()
        p.name = name
        p.hostname = "192.0.2.1"
        p.vpnAllowed = vpn
        return p
    }

    func testProfilesSavedBeforeTheSettingExistedAreStillVpnProfiles() throws {
        let old = #"{"name":"a1-ubuntu","hostname":"192.0.2.1","proxyMode":"Full VPN (utun)"}"#
        let decoded = try JSONDecoder().decode(VPNProfile.self, from: Data(old.utf8))
        XCTAssertTrue(decoded.vpnAllowed)
        XCTAssertNil(decoded.vpnRefusal)
    }

    func testTheSettingIsSaved() throws {
        let saved = try JSONEncoder().encode(profile("files", vpn: false))
        let decoded = try JSONDecoder().decode(VPNProfile.self, from: saved)
        XCTAssertFalse(decoded.vpnAllowed)
        XCTAssertNotNil(decoded.vpnRefusal)
        XCTAssertTrue(decoded.vpnRefusal?.contains("files") ?? false)
    }

    func testFailoverSkipsSshOnlyProfiles() {
        let a = profile("a"), files = profile("files", vpn: false), b = profile("b")
        let list = [a, files, b]
        XCTAssertEqual(VPNManager.nextFailoverProfile(in: list, after: a.id)?.id, b.id)
        XCTAssertEqual(VPNManager.nextFailoverProfile(in: list, after: b.id)?.id, a.id, "wraps round to the start")
        XCTAssertEqual(VPNManager.nextFailoverProfile(in: [files, a], after: nil)?.id, a.id)
    }

    func testNoFailoverWhenNoOtherProfileIsAVpn() {
        let a = profile("a"), files = profile("files", vpn: false)
        XCTAssertNil(VPNManager.nextFailoverProfile(in: [a, files], after: a.id))
        XCTAssertNil(VPNManager.nextFailoverProfile(in: [a], after: a.id))
        XCTAssertNil(VPNManager.nextFailoverProfile(in: [files], after: nil))
    }

    func testFailoverOrderIsUnchangedWhenEveryProfileIsAVpn() {
        let a = profile("a"), b = profile("b"), c = profile("c")
        XCTAssertEqual(VPNManager.nextFailoverProfile(in: [a, b, c], after: b.id)?.id, c.id)
        XCTAssertEqual(VPNManager.nextFailoverProfile(in: [a, b, c], after: c.id)?.id, a.id)
    }
}
