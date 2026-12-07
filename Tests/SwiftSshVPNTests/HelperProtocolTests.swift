import XCTest
import Darwin
@testable import SwiftSshVPN
import HelperAuthorization

final class HelperProtocolTests: XCTestCase {
    func testProtocolVersionValidationAllowsInfoAndRejectsMismatches() {
        XCTAssertNil(HelperProtocol.validateVersion(nil, cmd: "info"))
        XCTAssertNil(HelperProtocol.validateVersion("1", cmd: "info"))

        XCTAssertNil(HelperProtocol.validateVersion(HelperProtocol.version, cmd: "start"))
        XCTAssertNotNil(HelperProtocol.validateVersion(nil, cmd: "start"))
        XCTAssertNotNil(HelperProtocol.validateVersion("4", cmd: "start"))
        XCTAssertNotNil(HelperProtocol.validateVersion("999", cmd: "stop"))
    }

    func testHelperRunOwnershipPreventsStalePollOrStopFromAffectingNewRun() {
        XCTAssertFalse(HelperRunOwnership.pollMatches(requestedRunId: "run-A", activeRunId: nil))
        XCTAssertFalse(HelperRunOwnership.pollMatches(requestedRunId: "run-A", activeRunId: "run-B"))
        XCTAssertTrue(HelperRunOwnership.pollMatches(requestedRunId: "run-B", activeRunId: "run-B"))
        XCTAssertTrue(HelperRunOwnership.pollMatches(requestedRunId: nil, activeRunId: "run-B"))

        XCTAssertFalse(HelperRunOwnership.stopShouldProceed(requestedRunId: "run-A", activeRunId: nil))
        XCTAssertFalse(HelperRunOwnership.stopShouldProceed(requestedRunId: "run-A", activeRunId: "run-B"))
        XCTAssertTrue(HelperRunOwnership.stopShouldProceed(requestedRunId: "run-B", activeRunId: "run-B"))
        // A client stop must name its run: an unscoped or empty stop can never stop run B.
        XCTAssertFalse(HelperRunOwnership.stopShouldProceed(requestedRunId: nil, activeRunId: "run-B"))
        XCTAssertFalse(HelperRunOwnership.stopShouldProceed(requestedRunId: "", activeRunId: "run-B"))
    }

    func testRouteRefreshMustNameTheActiveRun() {
        XCTAssertTrue(HelperRunOwnership.routeRefreshAllowed(requestedRunId: "run-B", activeRunId: "run-B"))
        XCTAssertFalse(HelperRunOwnership.routeRefreshAllowed(requestedRunId: "run-A", activeRunId: "run-B"))
        XCTAssertFalse(HelperRunOwnership.routeRefreshAllowed(requestedRunId: "run-A", activeRunId: nil))
        // Unlike poll, an unscoped refresh is refused so a stale client cannot disturb run B.
        XCTAssertFalse(HelperRunOwnership.routeRefreshAllowed(requestedRunId: nil, activeRunId: "run-B"))
        XCTAssertFalse(HelperRunOwnership.routeRefreshAllowed(requestedRunId: "", activeRunId: "run-B"))
    }

    func testKillSwitchChangeRequiresOwningRun() {
        // Blocking: only the active run.
        XCTAssertTrue(HelperRunOwnership.killSwitchChangeAllowed(block: true, requestedRunId: "B", activeRunId: "B", pfOwnerRunId: "B"))
        XCTAssertFalse(HelperRunOwnership.killSwitchChangeAllowed(block: true, requestedRunId: "A", activeRunId: "B", pfOwnerRunId: "B"))
        XCTAssertFalse(HelperRunOwnership.killSwitchChangeAllowed(block: true, requestedRunId: nil, activeRunId: "B", pfOwnerRunId: "B"))
        XCTAssertFalse(HelperRunOwnership.killSwitchChangeAllowed(block: true, requestedRunId: "A", activeRunId: nil, pfOwnerRunId: "A"))

        // Unblocking: the active run, or the run still owning preserved protection.
        XCTAssertTrue(HelperRunOwnership.killSwitchChangeAllowed(block: false, requestedRunId: "B", activeRunId: "B", pfOwnerRunId: "B"))
        XCTAssertFalse(HelperRunOwnership.killSwitchChangeAllowed(block: false, requestedRunId: "A", activeRunId: "B", pfOwnerRunId: "A"),
                       "a stale run must not clear PF while a successor is active")
        XCTAssertFalse(HelperRunOwnership.killSwitchChangeAllowed(block: false, requestedRunId: nil, activeRunId: "B", pfOwnerRunId: "B"))
        XCTAssertFalse(HelperRunOwnership.killSwitchChangeAllowed(block: false, requestedRunId: nil, activeRunId: nil, pfOwnerRunId: nil))
        XCTAssertTrue(HelperRunOwnership.killSwitchChangeAllowed(block: false, requestedRunId: "A", activeRunId: nil, pfOwnerRunId: "A"))
        XCTAssertFalse(HelperRunOwnership.killSwitchChangeAllowed(block: false, requestedRunId: "A", activeRunId: nil, pfOwnerRunId: "C"))
    }

    func testStartupRecoveryDecisions() {
        let live = HelperRunJournal(runId: "R", runDir: "/var/run/swiftsshvpn/session-1", pid: 42, appPid: 7, pfOwnerRunId: "R", pfActive: true)
        let noPf = HelperRunJournal(runId: "R", runDir: "/var/run/swiftsshvpn/session-1", pid: 42, appPid: 7)
        typealias R = HelperStartupRecovery

        // Restarting the daemon with a live VPN process keeps it, and its protection.
        XCTAssertEqual(R.decide(journal: .valid(live), runAlive: true, appAlive: true, anchorHasRules: true), .adopt)
        XCTAssertEqual(R.decide(journal: .valid(noPf), runAlive: true, appAlive: false, anchorHasRules: false), .adopt)

        // Run gone, app alive, protection configured: keep it for the app to hand over.
        XCTAssertEqual(R.decide(journal: .valid(live), runAlive: false, appAlive: true, anchorHasRules: true), .keepProtection)

        // Crashed run with nothing alive to own protection: clean up.
        XCTAssertEqual(R.decide(journal: .valid(live), runAlive: false, appAlive: false, anchorHasRules: true), .cleanup)
        XCTAssertEqual(R.decide(journal: .valid(noPf), runAlive: false, appAlive: true, anchorHasRules: false), .cleanup)

        // Unreadable journal with our anchor loaded fails closed.
        XCTAssertEqual(R.decide(journal: .malformed, runAlive: false, appAlive: false, anchorHasRules: true), .failClosed)
        XCTAssertEqual(R.decide(journal: .malformed, runAlive: false, appAlive: false, anchorHasRules: false), .cleanup)

        // No journal: nothing recorded as owned (also the upgrade path from older helpers).
        XCTAssertEqual(R.decide(journal: .missing, runAlive: false, appAlive: false, anchorHasRules: true), .cleanup)
    }

    func testDaemonShutdownKeepsTheKillSwitchWhileItsAppIsConnected() {
        typealias O = HelperRunOwnership
        // Round 6: `launchctl kickstart -k` under Strict PF released protection on SIGTERM,
        // and traffic left on en0 for about 3 s until the app's repair re-enabled it.
        XCTAssertTrue(O.keepKillSwitchOnShutdown(pfActive: true, pfOwnerRunId: "R", ownerAppAlive: true))
        XCTAssertFalse(O.keepKillSwitchOnShutdown(pfActive: true, pfOwnerRunId: "R", ownerAppAlive: false),
                       "with the app gone, nothing would ever release it")
        XCTAssertFalse(O.keepKillSwitchOnShutdown(pfActive: false, pfOwnerRunId: "R", ownerAppAlive: true))
        XCTAssertFalse(O.keepKillSwitchOnShutdown(pfActive: true, pfOwnerRunId: nil, ownerAppAlive: true),
                       "unowned protection is not handed over")
        XCTAssertFalse(O.keepKillSwitchOnShutdown(pfActive: true, pfOwnerRunId: "", ownerAppAlive: true))

        // What the stopping daemon leaves behind: the run is stopped, protection and its app
        // are still recorded, so the next daemon keeps protection for the app's repair.
        let afterShutdown = HelperRunJournal(appPid: 7, pfOwnerRunId: "R", pfActive: true, vpsIP: "203.0.113.5", sshPort: 22)
        XCTAssertFalse(afterShutdown.isEmpty)
        XCTAssertEqual(
            HelperStartupRecovery.decide(journal: .valid(afterShutdown), runAlive: false, appAlive: true, anchorHasRules: true),
            .keepProtection
        )
        XCTAssertEqual(
            HelperStartupRecovery.decide(journal: .valid(afterShutdown), runAlive: false, appAlive: false, anchorHasRules: true),
            .cleanup
        )
    }

    func testUninstallReleasesTheKillSwitchAfterStoppingTheDaemon() {
        let cmd = TunnelHelperClient.uninstallShellCommand()
        guard let bootout = cmd.range(of: "launchctl bootout system/\(TunnelHelperClient.daemonLabel)"),
              let flush = cmd.range(of: "/sbin/pfctl -a '\(PfKillSwitchPolicy.anchorName)' -F all"),
              let release = cmd.range(of: "/sbin/pfctl -X \"$(/bin/cat /var/run/swiftsshvpn/pf_killswitch.token)\""),
              let removeRunDir = cmd.range(of: "/bin/rm -rf") else {
            return XCTFail("uninstall command is missing a step: \(cmd)")
        }
        XCTAssertLessThan(bootout.lowerBound, flush.lowerBound, "the daemon must be gone before PF is released")
        XCTAssertLessThan(flush.lowerBound, release.lowerBound)
        XCTAssertLessThan(release.lowerBound, removeRunDir.lowerBound, "the token file is read before it is deleted")
    }

    func testRunJournalRoundTripsAndReportsEmptiness() throws {
        let journal = HelperRunJournal(runId: "R", runDir: "/d", pid: 1, appPid: 2, pfOwnerRunId: "R", pfActive: true, vpsIP: "203.0.113.5", sshPort: 2222)
        let decoded = try JSONDecoder().decode(HelperRunJournal.self, from: JSONEncoder().encode(journal))
        XCTAssertEqual(decoded, journal)
        XCTAssertFalse(journal.isEmpty)
        XCTAssertTrue(HelperRunJournal().isEmpty)
        XCTAssertFalse(HelperRunJournal(pfOwnerRunId: "A").isEmpty, "preserved protection with no process is still owned")
    }

    func testClientNeverSendsUnscopedStop() {
        XCTAssertNil(TunnelHelperClient.stopRequest(runId: nil))
        XCTAssertNil(TunnelHelperClient.stopRequest(runId: ""))
        let req = TunnelHelperClient.stopRequest(runId: "R", preserveKillSwitch: true)
        XCTAssertEqual(req?.cmd, "stop")
        XCTAssertEqual(req?.runId, "R")
        XCTAssertEqual(req?.preserveKillSwitch, true)

        XCTAssertEqual(TunnelHelperClient.stopOutcome(from: HelperControlResponse(ok: true, status: "stopped")), .stopped)
        XCTAssertEqual(TunnelHelperClient.stopOutcome(from: HelperControlResponse(ok: true, status: "already_stopped")), .alreadyStopped)
        XCTAssertEqual(TunnelHelperClient.stopOutcome(from: HelperControlResponse(ok: true, status: HelperStatus.superseded)), .superseded)
        XCTAssertEqual(
            TunnelHelperClient.stopOutcome(from: HelperControlResponse(ok: true, error: "slow", status: "stop_timed_out")),
            .stopTimedOut("slow")
        )
    }

    func testHevTunnelConfigDefaultsAndClamping() {
        let def = HevTunnelConfig.default
        XCTAssertEqual(def.mtu, 8500)
        XCTAssertFalse(def.multiQueue)
        XCTAssertEqual(def.taskStackSize, 606_208)
        XCTAssertEqual(def.tcpBufferSize, 524_288)
        XCTAssertEqual(def.connectTimeoutMs, 15_000)
        XCTAssertEqual(def.readWriteTimeoutMs, 3_600_000)

        let extreme = HevTunnelConfig(
            mtu: 100,
            multiQueue: true,
            taskStackSize: 1000,
            tcpBufferSize: 100_000_000,
            connectTimeoutMs: 10,
            readWriteTimeoutMs: 9_999_999
        )
        XCTAssertEqual(extreme.mtu, 576)
        XCTAssertTrue(extreme.multiQueue)
        XCTAssertEqual(extreme.taskStackSize, 65_536)
        XCTAssertEqual(extreme.tcpBufferSize, 4_194_304)
        XCTAssertEqual(extreme.connectTimeoutMs, 1_000)
        XCTAssertEqual(extreme.readWriteTimeoutMs, 3_600_000)
        XCTAssertEqual(HevTunnelConfig(readWriteTimeoutMs: 1).readWriteTimeoutMs, 5_000)
    }

    func testHevTunnelConfigMigratesLegacyIdleTimeout() throws {
        func decode(_ json: String) throws -> HevTunnelConfig {
            try JSONDecoder().decode(HevTunnelConfig.self, from: Data(json.utf8))
        }
        // Profiles saved by earlier builds carry the 2- or 10-minute default of their time.
        XCTAssertEqual(try decode(#"{"readWriteTimeoutMs":120000}"#).readWriteTimeoutMs, 3_600_000)
        XCTAssertEqual(try decode(#"{"readWriteTimeoutMs":600000}"#).readWriteTimeoutMs, 3_600_000)
        XCTAssertEqual(try decode("{}").readWriteTimeoutMs, 3_600_000)
        // Any other stored value is kept (clamped).
        XCTAssertEqual(try decode(#"{"readWriteTimeoutMs":1800000}"#).readWriteTimeoutMs, 1_800_000)
        XCTAssertEqual(try decode(#"{"readWriteTimeoutMs":99999999}"#).readWriteTimeoutMs, 3_600_000)

        let roundTripped = try JSONDecoder().decode(
            HevTunnelConfig.self,
            from: JSONEncoder().encode(HevTunnelConfig(readWriteTimeoutMs: 900_000))
        )
        XCTAssertEqual(roundTripped.readWriteTimeoutMs, 900_000)

        // Once saved by this build, 10 minutes is the user's choice and stays.
        let chosen = HevTunnelConfig(readWriteTimeoutMs: 600_000)
        XCTAssertEqual(try JSONDecoder().decode(HevTunnelConfig.self, from: JSONEncoder().encode(chosen)), chosen)
    }

    func testOpenFileSoftLimitOnlyRaisesUpToDarwinMax() {
        XCTAssertEqual(ProcessLimits.desiredOpenFileSoftLimit(current: 256, hard: rlim_t(Int64.max)), 10_240)
        XCTAssertEqual(ProcessLimits.desiredOpenFileSoftLimit(current: 256, hard: 4_096), 4_096)
        XCTAssertEqual(ProcessLimits.desiredOpenFileSoftLimit(current: 20_000, hard: rlim_t(Int64.max)), 20_000)
    }

    func testPfKillSwitchPolicyRendersValidAnchorAndRejectsInjection() {
        let rules = PfKillSwitchPolicy.renderAnchorRules(
            vpsIP: "168.138.193.187",
            sshPort: 2222,
            utunInterface: "utun",
            bypassCidrs: ["192.168.0.0/16", "invalid;drop all", "10.0.0.0/8"]
        )
        XCTAssertNotNil(rules)
        XCTAssertTrue(rules!.contains("pass quick on lo0 all no state"))
        XCTAssertTrue(rules!.contains("pass out quick proto tcp from any to 168.138.193.187 port 2222 no state"))
        XCTAssertTrue(rules!.contains("pass out quick on utun all no state"))
        XCTAssertTrue(rules!.contains("pass out quick from any to 192.168.0.0/16 no state"))
        XCTAssertTrue(rules!.contains("pass out quick from any to 10.0.0.0/8 no state"))
        XCTAssertFalse(rules!.contains("invalid;drop"))
        XCTAssertTrue(rules!.hasSuffix("block drop out all\n"))

        if FileManager.default.isExecutableFile(atPath: "/sbin/pfctl") {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
            proc.arguments = ["-n", "-a", PfKillSwitchPolicy.anchorName, "-f", "-"]
            proc.standardInput = {
                let p = Pipe()
                p.fileHandleForWriting.write(Data(rules!.utf8))
                try? p.fileHandleForWriting.close()
                return p
            }()
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try? proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0)
        }

        XCTAssertNil(PfKillSwitchPolicy.renderAnchorRules(vpsIP: "not-an-ip;rm -rf /", sshPort: 22))
        XCTAssertNil(PfKillSwitchPolicy.renderAnchorRules(vpsIP: "1.2.3.4", sshPort: 70000))
    }

    func testPfKillSwitchPolicyUsesConstTableForLargeBypassLists() throws {
        var cidrs: [String] = []
        cidrs.reserveCapacity(5_504)
        for a in 1...22 {
            for b in 0..<250 where cidrs.count < 5_499 {
                cidrs.append("\(a).\(b).0.0/16")
            }
        }
        cidrs.append(contentsOf: ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7", "fe80::/10"])

        let rules = PfKillSwitchPolicy.renderAnchorRules(
            vpsIP: "168.138.193.187",
            sshPort: 22,
            utunInterface: "utun",
            bypassCidrs: cidrs
        )
        XCTAssertNotNil(rules)
        let rendered = try XCTUnwrap(rules)
        XCTAssertTrue(rendered.contains("table <swiftsshvpn_bypass> const {"))
        XCTAssertTrue(rendered.contains("pass out quick from any to <swiftsshvpn_bypass> no state"))
        XCTAssertFalse(rendered.contains("pass out quick from any to 1.0.0.0/16"))
        XCTAssertTrue(rendered.hasSuffix("block drop out all\n"))

        if FileManager.default.isExecutableFile(atPath: "/sbin/pfctl") {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
            proc.arguments = ["-n", "-a", PfKillSwitchPolicy.anchorName, "-f", "-"]
            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("swiftsshvpn-test-pf-\(UUID().uuidString).conf")
            try Data(rendered.utf8).write(to: tmpURL)
            defer { try? FileManager.default.removeItem(at: tmpURL) }
            proc.standardInput = try FileHandle(forReadingFrom: tmpURL)
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0)
        }
    }

    func testPfKillSwitchPolicyExtractsConcreteUtunInterfaceFromStatus() {
        XCTAssertEqual(PfKillSwitchPolicy.utunInterface(fromStatus: "running:utun10"), "utun10")
        XCTAssertEqual(PfKillSwitchPolicy.utunInterface(fromStatus: " running:utun0\n"), "utun0")
        XCTAssertNil(PfKillSwitchPolicy.utunInterface(fromStatus: "running:utun"))
        XCTAssertNil(PfKillSwitchPolicy.utunInterface(fromStatus: "running:en0"))
        XCTAssertNil(PfKillSwitchPolicy.utunInterface(fromStatus: "running:utun10;drop"))
        XCTAssertNil(PfKillSwitchPolicy.utunInterface(fromStatus: "starting"))
        XCTAssertNil(PfKillSwitchPolicy.utunInterface(fromStatus: "stopped"))
        XCTAssertNil(PfKillSwitchPolicy.utunInterface(fromStatus: "error:failed"))
    }

    func testPfEnableRequiresSuccessfulExitAndTokenOrConfirmedStatus() {
        var infoCalls = 0
        let enabledInfo = "Status: Enabled for 0 days 00:00:12           Debug: Urgent\n"
        let disabledInfo = "Status: Disabled                             Debug: Urgent\n"

        // Normal path: token on stderr, no status lookup needed.
        XCTAssertEqual(
            PfKillSwitchPolicy.evaluateEnable(
                exitCode: 0,
                output: "\npf enabled\nToken : 1234567890\n",
                statusInfo: { infoCalls += 1; return enabledInfo }
            ),
            .enabled(token: "1234567890")
        )
        XCTAssertEqual(infoCalls, 0)

        // `pfctl -E` failed: never active, even if PF happens to report Enabled.
        guard case .failed(let reason, let stray) = PfKillSwitchPolicy.evaluateEnable(
            exitCode: 1,
            output: "pfctl: DIOCSTARTREF: Operation not permitted",
            statusInfo: { infoCalls += 1; return enabledInfo }
        ) else {
            return XCTFail("a failed pfctl -E must not report PF enabled")
        }
        XCTAssertTrue(reason.contains("exit 1"))
        XCTAssertTrue(reason.contains("Operation not permitted"))
        XCTAssertNil(stray)
        XCTAssertEqual(infoCalls, 0)

        // Failed exit that still printed a token: the token must be handed back for release.
        XCTAssertEqual(
            PfKillSwitchPolicy.evaluateEnable(exitCode: 2, output: "Token : 42\n", statusInfo: { enabledInfo }),
            .failed(reason: "pfctl -E failed (exit 2): Token : 42", strayToken: "42")
        )

        // No token: fall back to `pfctl -s info`.
        XCTAssertEqual(
            PfKillSwitchPolicy.evaluateEnable(exitCode: 0, output: "pf enabled\n", statusInfo: { enabledInfo }),
            .enabled(token: nil)
        )
        guard case .failed = PfKillSwitchPolicy.evaluateEnable(
            exitCode: 0, output: "pf enabled\n", statusInfo: { disabledInfo }
        ) else {
            return XCTFail("PF reported Disabled must fail")
        }
        guard case .failed = PfKillSwitchPolicy.evaluateEnable(
            exitCode: 0, output: "", statusInfo: { nil }
        ) else {
            return XCTFail("an unreadable PF status must fail")
        }
    }

    func testPfStatusAndTokenParsing() {
        XCTAssertTrue(PfKillSwitchPolicy.statusIsEnabled(info: "No ALTQ support in kernel\nStatus: Enabled for 1 days 02:03:04  Debug: Urgent\n"))
        XCTAssertFalse(PfKillSwitchPolicy.statusIsEnabled(info: "Status: Disabled  Debug: Urgent\n"))
        XCTAssertFalse(PfKillSwitchPolicy.statusIsEnabled(info: ""))
        XCTAssertEqual(PfKillSwitchPolicy.extractEnableToken(from: "pf enabled\nToken : 17\n"), "17")
        XCTAssertNil(PfKillSwitchPolicy.extractEnableToken(from: "Token : 17; rm -rf /"))
        XCTAssertNil(PfKillSwitchPolicy.extractEnableToken(from: "pf enabled\n"))
    }

    func testRouteCIDRParsingMasksHostBits() {
        let v4 = RouteCIDR("1.2.3.4/24")
        XCTAssertEqual(v4?.family, .inet)
        XCTAssertEqual(v4?.address, [1, 2, 3, 0])
        XCTAssertEqual(v4?.prefixLength, 24)
        XCTAssertEqual(RouteCIDR("10.255.255.255/9")?.address, [10, 128, 0, 0])
        XCTAssertEqual(RouteCIDR("8.8.8.8")?.prefixLength, 32)

        let v6 = RouteCIDR("2001:db8:abcd:12ff::1/52")
        XCTAssertEqual(v6?.family, .inet6)
        XCTAssertEqual(v6?.address.prefix(8), [0x20, 0x01, 0x0d, 0xb8, 0xab, 0xcd, 0x10, 0x00])
        XCTAssertEqual(v6?.address.suffix(8), [0, 0, 0, 0, 0, 0, 0, 0])

        XCTAssertNil(RouteCIDR("1.2.3.4/33"))
        XCTAssertNil(RouteCIDR("1.2.3.4/x"))
        XCTAssertNil(RouteCIDR("not-an-ip/8"))
        XCTAssertNil(RouteCIDR("fe80::1%en0/64"), "scoped addresses are left to the /sbin/route fallback")

        let list = RouteCIDR.parseList("# APNIC CN\n1.0.1.0/24\n\n  1.0.2.0/23  \nbogus\n2001:db8::/32\n")
        XCTAssertEqual(list.count, 3)
        XCTAssertEqual(list.map(\.prefixLength), [24, 23, 32])
    }

    func testRouteMessageLayoutForAddAndDelete() throws {
        let dst = try XCTUnwrap(RouteCIDR("1.0.1.0/24"))
        let gw = try XCTUnwrap(RouteAddress.parse("192.168.1.1")).bytes
        let add = try XCTUnwrap(RouteMessage.build(.add, destination: dst, gateway: gw, sequence: 7))

        let sinLen = MemoryLayout<sockaddr_in>.size
        XCTAssertEqual(add.count, RouteMessage.headerSize + 3 * sinLen)
        let header = add.withUnsafeBytes { $0.loadUnaligned(as: rt_msghdr.self) }
        XCTAssertEqual(Int(header.rtm_msglen), add.count)
        XCTAssertEqual(Int32(header.rtm_version), RTM_VERSION)
        XCTAssertEqual(Int32(header.rtm_type), RTM_ADD)
        XCTAssertEqual(header.rtm_addrs, RTA_DST | RTA_GATEWAY | RTA_NETMASK)
        XCTAssertEqual(header.rtm_flags & RTF_GATEWAY, RTF_GATEWAY)
        XCTAssertEqual(header.rtm_flags & RTF_UP, RTF_UP)
        XCTAssertEqual(header.rtm_seq, 7)

        // Addresses follow in RTA bit order: destination, gateway, netmask.
        func sinAddress(at index: Int) -> [UInt8] {
            let base = RouteMessage.headerSize + index * sinLen
            let sa = add.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: base, as: sockaddr_in.self) }
            XCTAssertEqual(Int(sa.sin_len), sinLen)
            XCTAssertEqual(Int32(sa.sin_family), AF_INET)
            var addr = sa.sin_addr
            return withUnsafeBytes(of: &addr) { Array($0) }
        }
        XCTAssertEqual(sinAddress(at: 0), [1, 0, 1, 0])
        XCTAssertEqual(sinAddress(at: 1), [192, 168, 1, 1])
        XCTAssertEqual(sinAddress(at: 2), [255, 255, 255, 0])

        let delete = try XCTUnwrap(RouteMessage.build(.delete, destination: dst, gateway: nil, sequence: 8))
        XCTAssertEqual(delete.count, RouteMessage.headerSize + 2 * sinLen)
        let delHeader = delete.withUnsafeBytes { $0.loadUnaligned(as: rt_msghdr.self) }
        XCTAssertEqual(Int32(delHeader.rtm_type), RTM_DELETE)
        XCTAssertEqual(delHeader.rtm_addrs, RTA_DST | RTA_NETMASK)

        // IPv6 uses sockaddr_in6 for every address.
        let dst6 = try XCTUnwrap(RouteCIDR("2001:db8::/32"))
        let gw6 = try XCTUnwrap(RouteAddress.parse("2001:db8::1")).bytes
        let add6 = try XCTUnwrap(RouteMessage.build(.add, destination: dst6, gateway: gw6, sequence: 9))
        XCTAssertEqual(add6.count, RouteMessage.headerSize + 3 * MemoryLayout<sockaddr_in6>.size)

        // Rejected combinations.
        XCTAssertNil(RouteMessage.build(.add, destination: dst, gateway: nil, sequence: 1), "add needs a gateway")
        XCTAssertNil(RouteMessage.build(.add, destination: dst, gateway: gw6, sequence: 1), "gateway family must match")
    }

    func testParseNetworkRefreshFingerprint() {
        XCTAssertEqual(
            TunnelHelperClient.parseNetworkRefreshFingerprint(from: "[helper] network refresh complete (en0/172.20.10.1)"),
            "en0/172.20.10.1"
        )
        XCTAssertNil(TunnelHelperClient.parseNetworkRefreshFingerprint(from: "[helper] starting utun"))
    }

    func testDaemonPlistAndInstallCommandAvoidLaunchdThrottle() {
        let plist = TunnelHelperClient.daemonPlistContent()
        XCTAssertTrue(plist.contains("<key>ThrottleInterval</key>"))
        XCTAssertTrue(plist.contains("<integer>1</integer>"))
        XCTAssertTrue(plist.contains("<key>RunAtLoad</key>"))

        let cmd = TunnelHelperClient.installShellCommand(
            helperExePath: "/tmp/helper",
            hevBinPath: "/tmp/hev",
            helperShPath: "/tmp/vpn.sh",
            authPath: "/tmp/auth.json",
            plistTempPath: "/tmp/helper.plist"
        )
        XCTAssertTrue(cmd.contains("set -e;"))
        XCTAssertTrue(cmd.contains("'/bin/launchctl' bootout system/\(TunnelHelperClient.daemonLabel)"))
        XCTAssertTrue(cmd.contains("'/bin/launchctl' print system/\(TunnelHelperClient.daemonLabel)"))
        XCTAssertTrue(cmd.contains("/bin/rm -f '\(TunnelHelperClient.socketPath)'"))
        XCTAssertTrue(cmd.contains("'/bin/launchctl' bootstrap system"))
        XCTAssertFalse(cmd.contains("kickstart -k"))
    }

    func testInstallCommandExecutionFailsOnMissingBinaryAndStuckLaunchd() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftsshvpn-install-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        let dstDir = root.appendingPathComponent("dst", isDirectory: true)
        let launchdDir = root.appendingPathComponent("launchd", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: launchdDir, withIntermediateDirectories: true)

        let helperSrc = srcDir.appendingPathComponent("SwiftSshVPNHelper")
        let hevSrc = srcDir.appendingPathComponent("hev-socks5-tunnel")
        let shSrc = srcDir.appendingPathComponent("vpn-helper.sh")
        let authSrc = srcDir.appendingPathComponent("auth.json")
        let plistSrc = srcDir.appendingPathComponent("daemon.plist")
        let plistDst = launchdDir.appendingPathComponent("com.swiftsshvpn.helper.plist")
        let sockDst = root.appendingPathComponent("helper.sock")

        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helperSrc)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: hevSrc)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: shSrc)
        try Data("{\"uid\":501}\n".utf8).write(to: authSrc)
        try Data("<plist/>\n".utf8).write(to: plistSrc)

        let fakeLaunchctl = root.appendingPathComponent("launchctl")
        let fakeLaunchctlStuck = root.appendingPathComponent("launchctl-stuck")
        try Data("""
        #!/bin/sh
        case "$1" in
          bootout) exit 0 ;;
          print) exit 1 ;;
          enable) exit 1 ;; # enable failure must remain isolated and not break install
          bootstrap) exit 0 ;;
        esac
        exit 0
        """.utf8).write(to: fakeLaunchctl)
        try Data("""
        #!/bin/sh
        case "$1" in
          print) exit 0 ;; # old job refuses to unload
        esac
        exit 0
        """.utf8).write(to: fakeLaunchctlStuck)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeLaunchctl.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeLaunchctlStuck.path)

        @discardableResult
        func runBash(_ cmd: String) throws -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", cmd]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        }

        // 1. Missing binary must fail non-zero rather than being masked by `launchctl enable || true`.
        let missingCmd = TunnelHelperClient.installShellCommand(
            helperExePath: srcDir.appendingPathComponent("does-not-exist").path,
            hevBinPath: hevSrc.path,
            helperShPath: shSrc.path,
            authPath: authSrc.path,
            plistTempPath: plistSrc.path,
            installDirOverride: dstDir.path,
            plistPathOverride: plistDst.path,
            socketPathOverride: sockDst.path,
            launchctlBin: fakeLaunchctl.path,
            skipChown: true
        )
        XCTAssertNotEqual(try runBash(missingCmd), 0, "missing source binary must fail install script")

        // 2. Stuck old launchd job must abort instead of overwriting files.
        let stuckCmd = TunnelHelperClient.installShellCommand(
            helperExePath: helperSrc.path,
            hevBinPath: hevSrc.path,
            helperShPath: shSrc.path,
            authPath: authSrc.path,
            plistTempPath: plistSrc.path,
            installDirOverride: dstDir.path,
            plistPathOverride: plistDst.path,
            socketPathOverride: sockDst.path,
            launchctlBin: fakeLaunchctlStuck.path,
            skipChown: true
        )
        XCTAssertNotEqual(try runBash(stuckCmd), 0, "stuck old job must abort before file replacement")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("SwiftSshVPNHelper").path))

        // 3. Valid files succeed even if `launchctl enable` returns exit code 1.
        let validCmd = TunnelHelperClient.installShellCommand(
            helperExePath: helperSrc.path,
            hevBinPath: hevSrc.path,
            helperShPath: shSrc.path,
            authPath: authSrc.path,
            plistTempPath: plistSrc.path,
            installDirOverride: dstDir.path,
            plistPathOverride: plistDst.path,
            socketPathOverride: sockDst.path,
            launchctlBin: fakeLaunchctl.path,
            skipChown: true
        )
        XCTAssertEqual(try runBash(validCmd), 0)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: dstDir.appendingPathComponent("SwiftSshVPNHelper").path))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: dstDir.appendingPathComponent("vpn-helper.sh").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: plistDst.path))
    }

    func testUnixSocketHelperProtocolRoundTripStartPollStop() throws {
        // Exercises info, version rejection, start, poll, run-ID isolation, and stop over AF_UNIX.
        let sockPath = NSTemporaryDirectory() + "swiftsshvpn-test-\(UUID().uuidString.prefix(8)).sock"
        unlink(sockPath)
        defer { unlink(sockPath) }

        let listenFd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFd, 0)
        defer { Darwin.close(listenFd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = sockPath.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
                strncpy(dst, cstr, maxLen - 1)
            }
        }
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)
        XCTAssertEqual(Darwin.listen(listenFd, 16), 0)

        final class MockDaemonState: @unchecked Sendable {
            let lock = NSLock()
            var activeRunId: String?
            var running = true
        }
        let daemonState = MockDaemonState()

        let serverQueue = DispatchQueue(label: "test.mock.helper")
        serverQueue.async {
            while daemonState.lock.withLock({ daemonState.running }) {
                let cfd = Darwin.accept(listenFd, nil, nil)
                if cfd < 0 { break }
                defer { Darwin.close(cfd) }
                HelperSocket.applyIoTimeouts(fd: cfd)
                guard let line = HelperSocket.readRequestLine(fd: cfd, deadline: Date().addingTimeInterval(2)),
                      let req = try? JSONDecoder().decode(HelperControlRequest.self, from: line) else {
                    continue
                }
                let resp: HelperControlResponse
                if let err = HelperProtocol.validateVersion(req.version, cmd: req.cmd) {
                    resp = HelperControlResponse(ok: false, error: err, version: HelperProtocol.version)
                } else {
                    switch req.cmd {
                    case "info":
                        resp = HelperControlResponse(ok: true, version: HelperProtocol.version, authorized: true)
                    case "start":
                        let rid = req.runId ?? "auto"
                        daemonState.lock.withLock { daemonState.activeRunId = rid }
                        resp = HelperControlResponse(ok: true, runDir: "/tmp/mock", runId: rid)
                    case "poll":
                        let active = daemonState.lock.withLock { daemonState.activeRunId }
                        if HelperRunOwnership.pollMatches(requestedRunId: req.runId, activeRunId: active) {
                            resp = HelperControlResponse(ok: true, runId: active, status: "running:utun9", logDelta: "[helper] ready\n", nextOffset: 15)
                        } else {
                            resp = HelperControlResponse(ok: true, runId: req.runId, status: "stopped", logDelta: "", nextOffset: req.offset ?? 0)
                        }
                    case "stop":
                        let status: String = daemonState.lock.withLock {
                            if HelperRunOwnership.stopShouldProceed(requestedRunId: req.runId, activeRunId: daemonState.activeRunId) {
                                daemonState.activeRunId = nil
                                return "stopped"
                            }
                            return daemonState.activeRunId == nil ? "already_stopped" : HelperStatus.superseded
                        }
                        resp = HelperControlResponse(ok: true, runId: req.runId, status: status)
                    default:
                        resp = HelperControlResponse(ok: false, error: "unsupported")
                    }
                }
                if let data = try? JSONEncoder().encode(resp) {
                    HelperSocket.writeResponseLine(fd: cfd, payload: data)
                }
            }
        }
        defer {
            daemonState.lock.withLock { daemonState.running = false }
            Darwin.shutdown(listenFd, SHUT_RDWR)
        }

        // 1. Mismatched version rejected on start, allowed on info
        let info = try TunnelHelperClient.sendSocketRequest(HelperControlRequest(version: "0", cmd: "info"), socketPath: sockPath)
        XCTAssertTrue(info.ok)
        XCTAssertEqual(info.version, HelperProtocol.version)

        let badStart = try TunnelHelperClient.sendSocketRequest(HelperControlRequest(version: "4", cmd: "start"), socketPath: sockPath)
        XCTAssertFalse(badStart.ok)
        XCTAssertTrue(badStart.error?.contains("protocol version") == true)

        // 2. Valid start -> poll -> stale stop rejected -> matching stop succeeds
        let start = try TunnelHelperClient.sendSocketRequest(HelperControlRequest(cmd: "start", runId: "run-2"), socketPath: sockPath)
        XCTAssertTrue(start.ok)
        XCTAssertEqual(start.runId, "run-2")

        let poll2 = try TunnelHelperClient.sendSocketRequest(HelperControlRequest(cmd: "poll", runId: "run-2", offset: 0), socketPath: sockPath)
        XCTAssertEqual(poll2.status, "running:utun9")

        let staleStop = try TunnelHelperClient.sendSocketRequest(HelperControlRequest(cmd: "stop", runId: "run-1"), socketPath: sockPath)
        XCTAssertEqual(staleStop.status, HelperStatus.superseded)

        let unscopedStop = try TunnelHelperClient.sendSocketRequest(HelperControlRequest(cmd: "stop"), socketPath: sockPath)
        XCTAssertEqual(unscopedStop.status, HelperStatus.superseded, "a stop without a run ID must not stop run-2")

        let pollStillAlive = try TunnelHelperClient.sendSocketRequest(HelperControlRequest(cmd: "poll", runId: "run-2", offset: 0), socketPath: sockPath)
        XCTAssertEqual(pollStillAlive.status, "running:utun9")

        let validStop = try TunnelHelperClient.sendSocketRequest(HelperControlRequest(cmd: "stop", runId: "run-2"), socketPath: sockPath)
        XCTAssertEqual(validStop.status, "stopped")
    }

    func testKillSwitchOwnershipPreservesActiveRunAgainstStaleStop() {
        func disables(_ requested: String?, active: String?, owner: String?, preserve: Bool = false) -> Bool {
            HelperRunOwnership.shouldDisableKillSwitchOnStop(
                requestedRunId: requested,
                activeRunId: active,
                pfOwnerRunId: owner,
                preserveKillSwitch: preserve
            )
        }
        XCTAssertFalse(disables("run-1", active: "run-2", owner: "run-2"),
                       "stale stop for run-1 must never disable kill switch for active run-2")
        XCTAssertFalse(disables(nil, active: "run-2", owner: "run-2"),
                       "a stop without a run ID must never disable protection")
        XCTAssertFalse(disables("run-1", active: nil, owner: "run-2"),
                       "a late stop must not clear protection a successor has taken over")
        XCTAssertFalse(disables("run-1", active: nil, owner: nil),
                       "a late stop must not clear unowned protection blindly")
        XCTAssertFalse(disables("run-2", active: "run-2", owner: "run-2", preserve: true),
                       "component replacement stop must preserve kill switch until successor is verified")
        XCTAssertTrue(disables("run-2", active: "run-2", owner: "run-2"),
                      "the current run releases its own protection on disconnect")
        XCTAssertTrue(disables("run-1", active: nil, owner: "run-1"),
                      "a run whose start failed after taking over protection can still release it")
    }

    func testHelperHeartbeatLossThresholds() {
        let t0 = Date(timeIntervalSince1970: 2000)
        XCTAssertFalse(TunnelHelperClient.shouldReportHeartbeatLoss(consecutiveFailures: 0, firstFailureAt: nil, now: t0))
        XCTAssertFalse(TunnelHelperClient.shouldReportHeartbeatLoss(consecutiveFailures: 1, firstFailureAt: t0, now: t0.addingTimeInterval(0.3)))
        XCTAssertFalse(TunnelHelperClient.shouldReportHeartbeatLoss(consecutiveFailures: 3, firstFailureAt: t0, now: t0.addingTimeInterval(0.9)))
        XCTAssertTrue(TunnelHelperClient.shouldReportHeartbeatLoss(consecutiveFailures: 4, firstFailureAt: t0, now: t0.addingTimeInterval(1.2)))
        XCTAssertTrue(TunnelHelperClient.shouldReportHeartbeatLoss(consecutiveFailures: 1, firstFailureAt: t0, now: t0.addingTimeInterval(3.1)))
    }
}
