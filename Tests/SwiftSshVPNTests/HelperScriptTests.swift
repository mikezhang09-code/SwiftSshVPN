import XCTest
@testable import SwiftSshVPN

/// Exercises functions from `vpn-helper.sh` without running its main body (which needs root,
/// a utun and live routes). Every top-level `name() { … }` block is extracted into a library,
/// sourced by a small bash driver, and the Tailscale CLI is replaced by a fake that keeps its
/// state in files.
final class HelperScriptTests: XCTestCase {
    private static let scriptURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources/SwiftSshVPN/Resources/vpn-helper.sh")

    private static let fakeTailscale = #"""
    #!/bin/bash
    state="$FAKE_TS_STATE"
    case "$1" in
      status) echo '{ "BackendState": "Running" }' ;;
      debug) printf '{\n  "ExitNodeID": "%s",\n  "CorpDNS": %s\n}\n' "$(cat "$state/exit" 2>/dev/null)" "$(cat "$state/dns" 2>/dev/null || echo true)" ;;
      set)
        [ -f "$state/hang" ] && sleep 10
        shift
        for a in "$@"; do
          case "$a" in
            --exit-node=*) printf '%s' "${a#--exit-node=}" > "$state/exit" ;;
            --accept-dns=*) printf '%s' "${a#--accept-dns=}" > "$state/dns" ;;
          esac
        done ;;
    esac
    """#

    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("helper-script-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir.appendingPathComponent("ts"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workDir.appendingPathComponent("session-test"), withIntermediateDirectories: true)

        let script = try String(contentsOf: Self.scriptURL, encoding: .utf8)
        var library: [String] = []
        var inFunction = false
        for line in script.components(separatedBy: "\n") {
            if !inFunction, line.range(of: #"^[a-z_][a-z0-9_]*\(\) \{$"#, options: .regularExpression) != nil {
                inFunction = true
            }
            if inFunction {
                library.append(line)
                if line == "}" { inFunction = false }
            }
        }
        XCTAssertFalse(inFunction, "an extracted function was not closed")
        try library.joined(separator: "\n").write(to: workDir.appendingPathComponent("lib.sh"), atomically: true, encoding: .utf8)

        let fake = workDir.appendingPathComponent("fake-tailscale")
        try Self.fakeTailscale.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workDir)
    }

    /// Runs `body` after sourcing the extracted functions, with Tailscale faked as running.
    private func run(_ body: String) throws -> (status: Int32, output: String) {
        let driver = """
        set -u
        export FAKE_TS_STATE="\(workDir.path)/ts"
        FAKE_TS="\(workDir.path)/fake-tailscale"
        CONTROL_DIR="\(workDir.path)/session-test"
        TAILSCALE_STATE_FILE="\(workDir.path)/tailscale_state"
        TAILSCALE_JOURNAL_VERSION=2
        TAILSCALE_DNS_MANAGED=0; TAILSCALE_EXIT_NODE_MANAGED=0; TAILSCALE_SAVED_EXIT_NODE=""
        TAILSCALE_UID=""; TAILSCALE_BIN=""
        . "\(workDir.path)/lib.sh"
        find_tailscale_bin() { TAILSCALE_BIN="$FAKE_TS"; return 0; }
        tailscale_daemon_running() { return 0; }
        \(body)
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = ["-c", driver]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (proc.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    private func setFake(exit: String, dns: Bool) throws {
        try exit.write(to: workDir.appendingPathComponent("ts/exit"), atomically: true, encoding: .utf8)
        try (dns ? "true" : "false").write(to: workDir.appendingPathComponent("ts/dns"), atomically: true, encoding: .utf8)
    }

    private func fakeState() -> (exit: String, dns: String) {
        let exit = (try? String(contentsOf: workDir.appendingPathComponent("ts/exit"), encoding: .utf8)) ?? ""
        let dns = (try? String(contentsOf: workDir.appendingPathComponent("ts/dns"), encoding: .utf8)) ?? ""
        return (exit, dns)
    }

    private func writeJournal(_ text: String) throws {
        try text.write(to: workDir.appendingPathComponent("tailscale_state"), atomically: true, encoding: .utf8)
    }

    private var journal: String? {
        try? String(contentsOf: workDir.appendingPathComponent("tailscale_state"), encoding: .utf8)
    }

    // MARK: - C3: Tailscale journal

    func testCrashJournalRestoresBothMagicDnsAndExitNode() throws {
        // Before: restoring MagicDNS deleted the journal while the exit node was still owed.
        try writeJournal("SAVED_DNS_MANAGED=1\nSAVED_EXIT_NODE=node-x\n")
        try setFake(exit: "", dns: false)
        _ = try run("load_tailscale_journal; restore_tailscale_magicdns; restore_tailscale_exit_node")
        XCTAssertEqual(fakeState().exit, "node-x")
        XCTAssertEqual(fakeState().dns, "true")
        XCTAssertNil(journal, "journal is removed only once every obligation is met")
    }

    func testUserSelectedDifferentExitNodeIsPreserved() throws {
        try writeJournal("SAVED_EXIT_NODE=node-x\n")
        try setFake(exit: "node-y", dns: true)
        _ = try run("load_tailscale_journal; restore_tailscale_exit_node")
        XCTAssertEqual(fakeState().exit, "node-y")
        XCTAssertNil(journal)
    }

    func testStartupDoesNotOverwriteAnUnfinishedJournal() throws {
        // Before: disabling MagicDNS rewrote the journal from memory and erased node-x.
        try writeJournal("SAVED_EXIT_NODE=node-x\n")
        try setFake(exit: "", dns: true)
        _ = try run("load_tailscale_journal; disable_tailscale_magicdns_if_active; pause_tailscale_exit_node_if_active")
        let text = try XCTUnwrap(journal)
        XCTAssertTrue(text.contains("SAVED_EXIT_NODE=node-x"), text)
        XCTAssertTrue(text.contains("SAVED_DNS_MANAGED=1"), text)
        XCTAssertTrue(text.contains("VERSION=2"), text)
        XCTAssertTrue(text.contains("OWNER=session-test"), text)
        XCTAssertEqual(fakeState().dns, "false")
    }

    func testPauseAndRestoreRoundTrip() throws {
        try setFake(exit: "node-z", dns: true)
        _ = try run("load_tailscale_journal; pause_tailscale_exit_node_if_active")
        XCTAssertEqual(fakeState().exit, "")
        XCTAssertTrue(journal?.contains("SAVED_EXIT_NODE=node-z") == true)
        _ = try run("load_tailscale_journal; restore_tailscale_exit_node")
        XCTAssertEqual(fakeState().exit, "node-z")
        XCTAssertNil(journal)
    }

    func testHungCliKeepsJournalAndStaysBounded() throws {
        try writeJournal("SAVED_EXIT_NODE=node-x\n")
        try setFake(exit: "", dns: true)
        FileManager.default.createFile(atPath: workDir.appendingPathComponent("ts/hang").path, contents: Data())
        let start = Date()
        _ = try run("load_tailscale_journal; restore_tailscale_exit_node")
        XCTAssertLessThan(Date().timeIntervalSince(start), 9, "each CLI call is capped at about 4 s")
        XCTAssertTrue(journal?.contains("SAVED_EXIT_NODE=node-x") == true, "a failed restore keeps the obligation")
    }

    // MARK: - C1: IPv6 readiness

    func testIpv6ReadinessRequiresBothRoutesOnlyWhenIpv6CanLeak() throws {
        func readiness(_ args: String) throws -> (Int32, String) {
            let r = try run("ipv6_readiness \(args)")
            return (r.status, r.output)
        }
        var r = try readiness("1 1 1 utun9 utun9")
        XCTAssertEqual(r.0, 0, r.1)
        r = try readiness("1 1 0 utun9 utun9")
        XCTAssertNotEqual(r.0, 0, "one missing half lets IPv6 bypass the tunnel: \(r.1)")
        r = try readiness("1 0 0 '' utun9")
        XCTAssertNotEqual(r.0, 0, "no IPv6 routes on an IPv6 network must fail, not pass: \(r.1)")
        r = try readiness("1 1 1 en0 utun9")
        XCTAssertNotEqual(r.0, 0, "lookup resolving to the physical interface fails: \(r.1)")
        r = try readiness("0 0 0 '' utun9")
        XCTAssertEqual(r.0, 0, r.1)
        XCTAssertTrue(r.1.contains("n/a"), "no IPv6 on the network is reported as not applicable: \(r.1)")
    }

    // MARK: - C2: bypass-aware probe selection

    func testIpv4InCidrFileMatchesConfiguredBypassPrefixes() throws {
        let file = workDir.appendingPathComponent("bypass.txt")
        try "1.0.1.0/24\n198.51.100.0/24\n10.0.0.0/8\n".write(to: file, atomically: true, encoding: .utf8)
        let cases: [(String, Bool)] = [
            ("198.51.100.1", true),
            ("93.184.216.34", false),
            ("10.255.0.1", true),
            ("1.0.1.255", true),
            ("1.0.2.0", false)
        ]
        for (ip, expected) in cases {
            let r = try run("ipv4_in_cidr_file \(ip) '\(file.path)'")
            XCTAssertEqual(r.status == 0, expected, "\(ip): \(r.output)")
        }
        XCTAssertNotEqual(try run("ipv4_in_cidr_file 1.2.3.4 ''").status, 0, "no bypass file means nothing is bypassed")
    }

    // MARK: - P3: VPS TCP tuning

    func testVpsTcpStateParsingAndMessages() {
        // Real output captured from an Ubuntu VPS (tabs separate the buffer fields).
        let before = VpsTcpTuningState.parse("cc=cubic\nqdisc=fq_codel\navail=reno cubic\nrmem=4096\t131072\t33554432\nwmem=4096\t16384\t4194304\nkernel=6.17.0-1020-oracle\n")
        XCTAssertEqual(before.congestionControl, "cubic")
        XCTAssertEqual(before.rmemMax, 33_554_432)
        XCTAssertEqual(before.wmemMax, 4_194_304)
        XCTAssertFalse(before.isTuned)
        XCTAssertFalse(before.bbrAvailable)
        XCTAssertEqual(
            VPNManager.vpsTcpStatusMessage(state: before, isApply: false),
            "VPS TCP: cubic + fq_codel · available: reno cubic · TCP buffer max 32 MB rx / 4 MB tx · kernel 6.17.0-1020-oracle (BBR module not loaded; Apply BBR will try to load it)"
        )

        let after = VpsTcpTuningState.parse("cc=bbr\nqdisc=fq\navail=reno cubic bbr\nrmem=4096 87380 33554432\nwmem=4096 65536 33554432\nkernel=6.8.0\n")
        XCTAssertTrue(after.isTuned)
        XCTAssertTrue(VPNManager.vpsTcpStatusMessage(state: after, isApply: true).hasPrefix("VPS BBR enabled: bbr + fq"))

        let noBbr = VpsTcpTuningState.parse("error=this kernel has no BBR (the tcp_bbr module is not available)\ncc=cubic\nqdisc=pfifo_fast\n")
        XCTAssertTrue(VPNManager.vpsTcpStatusMessage(state: noBbr, isApply: true).hasPrefix("BBR not applied: this kernel has no BBR"))

        let partial = VpsTcpTuningState.parse("cc=bbr\nqdisc=pfifo_fast\n")
        XCTAssertTrue(VPNManager.vpsTcpStatusMessage(state: partial, isApply: true).hasPrefix("BBR not active after applying"))

        XCTAssertFalse(VpsTcpTuningState.parse("").hasData)
    }

    func testVpsTuningCommandsAreValidShell() throws {
        for command in [VPNManager.vpsTcpStateCommand, VPNManager.vpsEnableBbrCommand] {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-n", "-c", command]
            let pipe = Pipe()
            proc.standardError = pipe
            try proc.run()
            proc.waitUntilExit()
            let err = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTAssertEqual(proc.terminationStatus, 0, err)
        }
        XCTAssertTrue(VPNManager.vpsEnableBbrCommand.contains("modprobe tcp_bbr"))
        XCTAssertTrue(VPNManager.vpsEnableBbrCommand.hasSuffix(VPNManager.vpsTcpStateCommand))
    }
}
