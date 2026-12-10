import XCTest
import HelperAuthorization
@testable import SwiftSshVPN

/// A failover keeps the previous VPS's tunnel up, with traffic blocked, until the next VPS is
/// connected, and hands it over when the two profiles want the same tunnel.
final class FailoverTunnelTests: XCTestCase {
    private typealias Settings = VPNManager.TunnelRunSettings

    func testARunServesAProfileThatDiffersOnlyInItsServer() {
        var first = VPNProfile()
        first.hostname = "192.0.2.1"
        var backup = first
        backup.id = UUID()
        backup.name = "Backup"
        backup.hostname = "192.0.2.2"
        backup.port = 2222
        backup.username = "other"
        backup.systemKillSwitch = true
        let run = Settings(profile: first, ipv6TcpEnabled: true)
        XCTAssertTrue(run.serves(Settings(profile: backup, ipv6TcpEnabled: true)))
    }

    func testARunWithOtherSettingsIsReplaced() {
        let base = VPNProfile()
        let run = Settings(profile: base, ipv6TcpEnabled: true)
        let changes: [(String, (inout VPNProfile) -> Void)] = [
            ("SOCKS port", { $0.socksPort = 1090 }),
            ("DNS servers", { $0.dnsServers = ["9.9.9.9"] }),
            ("bypassed networks", { $0.customBypassCIDRs = ["203.0.113.0/24"] }),
            ("tunnelled networks", { $0.customProxyCIDRs = ["198.51.100.0/24"] }),
            ("hev settings", { $0.hevConfig.mtu = 1500 })
        ]
        for (name, change) in changes {
            var other = base
            change(&other)
            XCTAssertFalse(run.serves(Settings(profile: other, ipv6TcpEnabled: true)), name)
        }
    }

    func testARunWithIpv6IsReplacedOnlyWhenTheVpsHasNone() {
        let profile = VPNProfile()
        let with = Settings(profile: profile, ipv6TcpEnabled: true)
        let without = Settings(profile: profile, ipv6TcpEnabled: false)
        XCTAssertFalse(with.serves(without), "it would accept IPv6 connections the VPS cannot make")
        XCTAssertTrue(without.serves(with))
        XCTAssertTrue(without.serves(without))
    }

    func testTheBackupsAddressIsKnownWithoutALookup() {
        let known = ["vps.example.com": "192.0.2.7"]
        XCTAssertEqual(VPNManager.heldTunnelAddress(hostname: " 192.0.2.1 ", known: known), "192.0.2.1")
        XCTAssertEqual(VPNManager.heldTunnelAddress(hostname: "2001:db8::1", known: known), "2001:db8::1")
        XCTAssertEqual(VPNManager.heldTunnelAddress(hostname: "VPS.example.com", known: known), "192.0.2.7")
        XCTAssertNil(VPNManager.heldTunnelAddress(hostname: "other.example.com", known: known))
    }

    func testDialingAnAddressKeepsTheHostKeyOfTheName() {
        XCTAssertEqual(
            OpenSshTunnelProcess.dialAddressOptions(address: "192.0.2.7", hostname: "VPS.example.com", port: 22),
            ["-o", "HostName=192.0.2.7", "-o", "HostKeyAlias=vps.example.com"]
        )
        XCTAssertEqual(
            OpenSshTunnelProcess.dialAddressOptions(address: "192.0.2.7", hostname: "vps.example.com", port: 2222).last,
            "HostKeyAlias=[vps.example.com]:2222"
        )
    }

    func testOnlyAnAnswerForTheRequestedVpsCounts() {
        XCTAssertNil(HelperRunOwnership.vpsMoveResult(nil, vpsIP: "192.0.2.2"))
        XCTAssertNil(HelperRunOwnership.vpsMoveResult("", vpsIP: "192.0.2.2"))
        XCTAssertNil(HelperRunOwnership.vpsMoveResult("192.0.2.1 ok\n", vpsIP: "192.0.2.2"), "the answer to an earlier request")
        XCTAssertEqual(HelperRunOwnership.vpsMoveResult("192.0.2.2 ok\n", vpsIP: "192.0.2.2"), true)
        XCTAssertEqual(HelperRunOwnership.vpsMoveResult("192.0.2.2 failed\n", vpsIP: "192.0.2.2"), false)
    }

    func testAChangeByHandKeepsTheTunnelOnlyBetweenFullVpnProfiles() {
        // Round 22: each hourly change by hand disconnected first, and traffic took the Mac's
        // own route for a few seconds.
        var current = VPNProfile()
        current.proxyMode = .fullVPN
        var next = VPNProfile()
        next.proxyMode = .fullVPN
        XCTAssertTrue(VPNManager.canSwitchKeepingTunnel(from: current, to: next, tunnelUp: true))
        XCTAssertFalse(VPNManager.canSwitchKeepingTunnel(from: current, to: next, tunnelUp: false),
                       "without a running tunnel there is nothing to keep")
        XCTAssertFalse(VPNManager.canSwitchKeepingTunnel(from: nil, to: next, tunnelUp: true))
        XCTAssertFalse(VPNManager.canSwitchKeepingTunnel(from: current, to: current, tunnelUp: true))
        var proxyOnly = next
        proxyOnly.proxyMode = .systemProxy
        XCTAssertFalse(VPNManager.canSwitchKeepingTunnel(from: current, to: proxyOnly, tunnelUp: true))
        XCTAssertFalse(VPNManager.canSwitchKeepingTunnel(from: proxyOnly, to: next, tunnelUp: true))
    }
}
