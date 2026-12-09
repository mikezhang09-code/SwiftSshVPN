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

    /// Behaves like the real CLI where it matters: `debug prefs` reports the stable node ID,
    /// `status --json` lists peers (ID before TailscaleIPs) and the active ExitNodeStatus, and
    /// `set --exit-node=` accepts only an IP (an unknown name or a stable ID fails, as in
    /// `exitNodeIPOfArg`). Peers: node-x 100.64.0.10, node-y 100.64.0.11, node-z 100.64.0.12,
    /// nkHQsH8FRg11CNTRL 100.88.1.2; list them in `ts/peers` to override.
    private static let fakeTailscale = #"""
    #!/bin/bash
    state="$FAKE_TS_STATE"
    peers() {
      if [ -f "$state/peers" ]; then cat "$state/peers"; else
        printf '%s\n' "node-x 100.64.0.10" "node-y 100.64.0.11" "node-z 100.64.0.12" "nkHQsH8FRg11CNTRL 100.88.1.2"
      fi
    }
    exit_id="$(cat "$state/exit" 2>/dev/null)"
    case "$1" in
      status)
        printf '{\n  "BackendState": "Running",\n  "Self": {\n    "ID": "nSelf",\n    "UserID": 1,\n    "TailscaleIPs": [\n      "100.64.0.1"\n    ]\n  },\n'
        if [ -n "$exit_id" ]; then
          ip="$(peers | awk -v id="$exit_id" '$1 == id { print $2 }')"
          printf '  "ExitNodeStatus": {\n    "ID": "%s",\n    "Online": true,\n    "TailscaleIPs": [\n      "%s/32",\n      "fd7a:115c:a1e0::9/128"\n    ]\n  },\n' "$exit_id" "$ip"
        fi
        printf '  "Peer": {\n'
        peers | while read -r id ip; do
          printf '    "nodekey:%s": {\n      "ID": "%s",\n      "UserID": 1,\n      "TailscaleIPs": [\n        "fd7a:115c:a1e0::%s",\n        "%s"\n      ],\n      "PrimaryRoutes": [\n        "10.9.9.0/24"\n      ]\n    },\n' "$id" "$id" "${#id}" "$ip"
        done
        printf '    "end": {}\n  }\n}\n' ;;
      debug) printf '{\n  "ExitNodeID": "%s",\n  "ExitNodeIP": "",\n  "CorpDNS": %s\n}\n' "$exit_id" "$(cat "$state/dns" 2>/dev/null || echo true)" ;;
      set)
        [ -f "$state/hang" ] && sleep 10
        shift
        for a in "$@"; do
          case "$a" in
            --exit-node=)
              : > "$state/exit" ;;
            --exit-node=*)
              v="${a#--exit-node=}"
              printf '%s' "$v" > "$state/lastset"
              id="$(peers | awk -v ip="$v" '$2 == ip { print $1 }')"
              if [ -z "$id" ]; then
                echo "invalid value \"$v\" for --exit-node; must be IP or peer hostname" >&2
                exit 1
              fi
              printf '%s' "$id" > "$state/exit" ;;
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
        TAILSCALE_JOURNAL_VERSION=3
        TAILSCALE_DNS_MANAGED=0; TAILSCALE_EXIT_NODE_MANAGED=0; TAILSCALE_SAVED_EXIT_NODE=""; TAILSCALE_SAVED_EXIT_NODE_IP=""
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

    private var lastSetExitNode: String {
        (try? String(contentsOf: workDir.appendingPathComponent("ts/lastset"), encoding: .utf8)) ?? ""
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
        XCTAssertTrue(text.contains("VERSION=3"), text)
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

    func testRestoreUsesTailscaleIpBecauseCliRejectsStableIds() throws {
        // Real-Mac bug: the app paused nkHQsH8FRg11CNTRL (from `debug prefs`) and then ran
        // `set --exit-node=nkHQsH8FRg11CNTRL`, which the CLI rejects, so the node never came back.
        try setFake(exit: "nkHQsH8FRg11CNTRL", dns: true)
        let pause = try run("load_tailscale_journal; pause_tailscale_exit_node_if_active")
        XCTAssertEqual(fakeState().exit, "")
        let text = try XCTUnwrap(journal, pause.output)
        XCTAssertTrue(text.contains("SAVED_EXIT_NODE=nkHQsH8FRg11CNTRL"), text)
        XCTAssertTrue(text.contains("SAVED_EXIT_NODE_IP=100.88.1.2"), text)
        let restore = try run("load_tailscale_journal; restore_tailscale_exit_node")
        XCTAssertEqual(fakeState().exit, "nkHQsH8FRg11CNTRL", restore.output)
        XCTAssertEqual(lastSetExitNode, "100.88.1.2")
        XCTAssertNil(journal, restore.output)
    }

    func testIdOnlyJournalFromOlderBuildIsResolvedThroughStatus() throws {
        // Journals written before the fix hold only the ID; it is looked up in `status --json`.
        try writeJournal("VERSION=2\nSAVED_DNS_MANAGED=0\nSAVED_EXIT_NODE=nkHQsH8FRg11CNTRL\n")
        try setFake(exit: "", dns: true)
        let r = try run("load_tailscale_journal; restore_tailscale_exit_node")
        XCTAssertEqual(fakeState().exit, "nkHQsH8FRg11CNTRL", r.output)
        XCTAssertNil(journal)
    }

    func testSavedIpIsUsedWhenTheNodeIsMissingFromStatus() throws {
        try writeJournal("SAVED_EXIT_NODE=node-q\nSAVED_EXIT_NODE_IP=100.64.0.99\n")
        try setFake(exit: "", dns: true)
        try "node-x 100.64.0.10\nnode-q 100.64.0.99\n".write(to: workDir.appendingPathComponent("ts/peers"), atomically: true, encoding: .utf8)
        // Peer present: the lookup and the saved address agree.
        var r = try run("load_tailscale_journal; restore_tailscale_exit_node")
        XCTAssertEqual(fakeState().exit, "node-q", r.output)

        // Unknown ID and no saved address: nothing is sent, and the obligation is kept.
        try writeJournal("SAVED_EXIT_NODE=node-gone\n")
        try setFake(exit: "", dns: true)
        r = try run("load_tailscale_journal; restore_tailscale_exit_node")
        XCTAssertEqual(fakeState().exit, "")
        XCTAssertTrue(r.output.contains("cannot find a Tailscale IP"), r.output)
        XCTAssertTrue(journal?.contains("SAVED_EXIT_NODE=node-gone") == true)
    }

    func testNodeLookupIgnoresOtherPeersAndNonTailscaleAddresses() throws {
        let r = try run("""
        s="$("$FAKE_TS" status --json)"
        printf '[%s][%s][%s][%s]' "$(tailscale_ipv4_for_node "$s" node-y)" "$(tailscale_ipv4_for_node "$s" node)" "$(tailscale_ipv4_for_node "$s" 100.64.0.7)" "$(tailscale_ipv4_for_node "$s" "")"
        """)
        XCTAssertEqual(r.output, "[100.64.0.11][][100.64.0.7][]")
    }

    func testHungCliKeepsJournalAndStaysBounded() throws {
        try writeJournal("SAVED_EXIT_NODE=node-x\n")
        try setFake(exit: "", dns: true)
        FileManager.default.createFile(atPath: workDir.appendingPathComponent("ts/hang").path, contents: Data())
        let start = Date()
        _ = try run("load_tailscale_journal; restore_tailscale_exit_node")
        // Two capped calls take about 8 s; the margin absorbs slow CI runners (9.03 s seen).
        // A hang would run far past it.
        XCTAssertLessThan(Date().timeIntervalSince(start), 12, "each CLI call is capped at about 4 s")
        XCTAssertTrue(journal?.contains("SAVED_EXIT_NODE=node-x") == true, "a failed restore keeps the obligation")
    }

    // MARK: - Network switch: VPS route follow-up

    func testVpsRouteIsAddedAgainOnceAfterANetworkChange() throws {
        // Round 7: the VPS route added the moment a switch is noticed often keeps a source
        // address that is about to go away; adding it again a moment later fixed SSH.
        let r = try run("""
        switch_vps_bypass_route() { echo "switch $1 $2 ${3:-none}"; }
        IFACE=en0; GATEWAY=192.168.110.1; GATEWAY6=""
        ROUTE_FOLLOWUP_TICKS=4
        for i in 1 2 3 4 5 6 7 8; do echo "tick $i"; tick_vps_route_followup; done
        ROUTE_FOLLOWUP_TICKS=0
        tick_vps_route_followup
        echo "idle done"
        """)
        XCTAssertEqual(r.status, 0, r.output)
        let lines = r.output.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.filter { $0.hasPrefix("switch ") }, ["switch en0 192.168.110.1 none"],
                       "exactly one re-add per network change: \(r.output)")
        let switchIndex = lines.firstIndex { $0.hasPrefix("switch ") }
        XCTAssertEqual(switchIndex.map { lines[$0 - 1] }, "tick 4", "the re-add waits four ticks (about 1 s): \(r.output)")
        XCTAssertTrue(r.output.contains("added the VPS route again"), r.output)
        XCTAssertFalse(r.output.contains("network refresh complete"),
                       "that line makes the app start fresh workers; a follow-up must not trigger it")
        XCTAssertTrue(r.output.hasSuffix("idle done\n"), "nothing happens without a pending follow-up: \(r.output)")
    }

    /// A failover moves the VPS route while the tunnel stays up.
    func testTheVpsRouteMovesToTheBackupAndTheAnswerNamesIt() throws {
        // Round 20: the pin must stay, or ssh to the backup fails until the gateway is learned again.
        let r = try run("""
        VPS_MOVE_FILE="$CONTROL_DIR/vps_move"; VPS_MOVED_FILE="$CONTROL_DIR/vps_moved"
        IFACE=en0; GATEWAY=192.168.71.1; GATEWAY6=""; VPS_IP=192.0.2.1; BYPASS_ADDED=1; BYPASS6_ADDED=0
        ROUTE_WORKS=1
        unpin_gateway_arp() { echo "unpin"; }
        check_gateway_pin() { echo "pin"; }
        switch_vps_bypass_route() { echo "route $VPS_IP $1 $2"; [ "$ROUTE_WORKS" -eq 1 ] && BYPASS_ADDED=1; }
        move_vps_route; echo "nothing asked: $VPS_IP"
        printf 192.0.2.2 > "$VPS_MOVE_FILE"; move_vps_route
        echo "answer: $(cat "$VPS_MOVED_FILE") vps=$VPS_IP left=$(ls "$CONTROL_DIR" | tr '\\n' ' ')"
        ROUTE_WORKS=0
        printf 192.0.2.3 > "$VPS_MOVE_FILE"; move_vps_route
        echo "answer: $(cat "$VPS_MOVED_FILE") added=$BYPASS_ADDED"
        """)
        XCTAssertEqual(r.output, """
        nothing asked: 192.0.2.1
        [helper] moving the VPS route from 192.0.2.1 to 192.0.2.2; the tunnel stays up
        route 192.0.2.2 en0 192.168.71.1
        pin
        answer: 192.0.2.2 ok vps=192.0.2.2 left=vps_moved 
        [helper] moving the VPS route from 192.0.2.2 to 192.0.2.3; the tunnel stays up
        route 192.0.2.3 en0 192.168.71.1
        pin
        answer: 192.0.2.3 failed added=0

        """)
    }

    func testOnlyANetworkChangeArmsTheRouteFollowUp() throws {
        // The main loop is not extracted; check the wiring in its text. An app-requested
        // rebuild already re-adds the route late enough (30 of 31 worked in round 7).
        let script = try String(contentsOf: Self.scriptURL, encoding: .utf8)
        func position(of needle: String) -> String.Index? { script.range(of: needle)?.lowerBound }
        let rebuild = try XCTUnwrap(position(of: #"echo "[helper] route rebuild requested by the app"#))
        let changed = try XCTUnwrap(position(of: #"echo "[helper] network changed ("#))
        let disarm = try XCTUnwrap(position(of: "NEXT_ROUTE_FOLLOWUP=0\n            else"))
        let arm = try XCTUnwrap(position(of: #"NEXT_ROUTE_FOLLOWUP="$ROUTE_FOLLOWUP_DELAY_TICKS""#))
        let complete = try XCTUnwrap(position(of: #"echo "[helper] network refresh complete"#))
        let apply = try XCTUnwrap(position(of: #"ROUTE_FOLLOWUP_TICKS="$NEXT_ROUTE_FOLLOWUP""#))
        XCTAssertTrue(rebuild < disarm && disarm < changed && changed < arm, "rebuild disarms, change arms")
        XCTAssertTrue(arm < complete && complete < apply, "armed only once the refresh completed")
        XCTAssertNotNil(script.range(of: "\n    tick_vps_route_followup\n"), "the watchdog loop ticks the follow-up")
    }

    // MARK: - Network still settling (round 15)

    func testOnlyAWrongVpsRouteIsGivenTimeToSettle() throws {
        // Round 15: the default route was on a USB iPhone (en9) for a moment while the VPS route
        // resolved to Wi-Fi (en0); two failed checks 0.25 s apart ended the whole VPN.
        let r = try run("""
        ROUTE_SETTLE_MAX=3; ROUTE_SETTLE_CHECKS=0
        may_keep_settling 1 && echo "leak waits" || echo "leak stops"
        echo "count=$ROUTE_SETTLE_CHECKS"
        for i in 1 2 3 4; do may_keep_settling 2 && echo "wait $i" || echo "give up $i"; done
        """)
        XCTAssertEqual(r.status, 0, r.output)
        XCTAssertEqual(r.output, "leak stops\ncount=0\nwait 1\nwait 2\nwait 3\ngive up 4\n",
                       "traffic that could bypass the tunnel never waits, and waiting is bounded")

        let script = try String(contentsOf: Self.scriptURL, encoding: .utf8)
        let loop = try XCTUnwrap(script.range(of: "NEXT_ROUTE_FOLLOWUP=0\nwhile true; do")).lowerBound
        let body = String(script[loop...])
        let complete = try XCTUnwrap(body.range(of: #"echo "[helper] network refresh complete"#)).lowerBound
        let settle = try XCTUnwrap(body.range(of: #"elif may_keep_settling "$VERIFY_RESULT"; then"#)).lowerBound
        let giveUp = try XCTUnwrap(body.range(of: "error:Route verification failed after network refresh")).lowerBound
        XCTAssertTrue(complete < settle && settle < giveUp)
        XCTAssertTrue(body[settle..<giveUp].contains("FORCE_NET_REFRESH=1"), "the next network check rebuilds the routes")
    }

    func testRouteVerificationTellsAWrongVpsRouteFromALeak() throws {
        // /sbin/route is called by its full path, so a copy of the function calls a fake instead.
        let r = try run("""
        eval "$(declare -f verify_full_vpn_routing | sed 's#/sbin/route#fake_route#g')"
        fake_route() {
          local dest="${@: -1}" out=utun21
          [ "$dest" = 203.0.113.9 ] && out="$VPS_OUT"
          [ "$dest" = 198.51.100.1 ] && out="$TRAFFIC_OUT"
          echo "  interface: $out"
        }
        VPS_IP=203.0.113.9; IFACE=en9; UTUN_IF=utun21; GATEWAY6=""; DNS_SERVERS="1.1.1.1 8.8.8.8"
        ROUTES6_LOW_ADDED=1; ROUTES6_HIGH_ADDED=1; IPV6_TCP_ENABLED=0; BYPASS_CIDR_FILE=""
        VPS_OUT=en9; TRAFFIC_OUT=utun21; verify_full_vpn_routing >/dev/null; echo "right=$?"
        VPS_OUT=en0; TRAFFIC_OUT=utun21; verify_full_vpn_routing >/dev/null; echo "vps=$?"
        VPS_OUT=en9; TRAFFIC_OUT=en9; verify_full_vpn_routing >/dev/null; echo "leak=$?"
        VPS_OUT=en0; TRAFFIC_OUT=en0; verify_full_vpn_routing >/dev/null; echo "both=$?"
        """)
        XCTAssertEqual(r.output, "right=0\nvps=2\nleak=1\nboth=1\n")
    }

    // MARK: - Original DNS servers (rounds 14 to 17b)

    /// A `networksetup` that keeps each service's servers in `dns/<service>`; a service without a
    /// file does not exist. Output as macOS prints it.
    private static let dnsSetup = #"""
    mkdir -p "$CONTROL_DIR/dns"
    cat > "$CONTROL_DIR/networksetup" <<'EOF'
    #!/bin/bash
    f="$(dirname "$0")/dns/$2"
    [ -f "$f" ] || { echo "$2 is not a recognized network service."; echo "** Error: The parameters were not valid."; exit 4; }
    case "$1" in
      -getdnsservers) if [ -s "$f" ]; then cat "$f"; else echo "There aren't any DNS Servers set on $2."; fi ;;
      -setdnsservers) shift 2; if [ "$1" = Empty ]; then : > "$f"; else printf '%s\n' "$@" > "$f"; fi ;;
    esac
    EOF
    chmod +x "$CONTROL_DIR/networksetup"
    NETWORKSETUP="$CONTROL_DIR/networksetup"
    DNS_JOURNAL_FILE="$CONTROL_DIR/db/dns_journal"
    DNS_SERVERS="1.1.1.1 8.8.8.8"
    ORIG_DNS=""
    dns() { read_service_dns "$1" || echo missing; }
    connect() { remember_original_dns "$1"; "$NETWORKSETUP" -setdnsservers "$1" $DNS_SERVERS; }
    journal() { if [ -f "$DNS_JOURNAL_FILE" ]; then wc -l < "$DNS_JOURNAL_FILE" | tr -d ' '; else echo none; fi; }
    : > "$CONTROL_DIR/dns/Wi-Fi"; : > "$CONTROL_DIR/dns/iPhone USB"

    """#

    func testBindingTwiceKeepsTheOriginalDnsServers() throws {
        // The retry after a failed route check binds a second time without restoring in between.
        let r = try run(Self.dnsSetup + """
        connect "iPhone USB"; connect "iPhone USB"
        echo "orig=$ORIG_DNS now=$(dns "iPhone USB") journal=$(journal)"
        restore_service_dns "iPhone USB" "$ORIG_DNS"
        echo "restored=$(dns "iPhone USB") journal=$(journal)"
        printf '9.9.9.9\\n2620:fe::fe\\n' > "$CONTROL_DIR/dns/Wi-Fi"
        connect Wi-Fi; connect Wi-Fi
        restore_service_dns Wi-Fi "$ORIG_DNS"
        echo "custom=$(dns Wi-Fi) journal=$(journal)"
        """)
        XCTAssertEqual(r.output, """
        orig=Empty now=1.1.1.1 8.8.8.8 journal=1
        restored=Empty journal=none
        custom=9.9.9.9 2620:fe::fe journal=none

        """)
    }

    func testDnsServersLeftByACrashAreRestoredOnTheNextConnect() throws {
        let r = try run(Self.dnsSetup + """
        connect Wi-Fi; connect "iPhone USB"
        # The next run uses other servers; Wi-Fi was changed by the user meanwhile.
        DNS_SERVERS="9.9.9.9"
        "$NETWORKSETUP" -setdnsservers Wi-Fi 8.8.4.4
        restore_leftover_dns
        echo "wifi=$(dns Wi-Fi) usb=$(dns "iPhone USB") journal=$(journal)"
        """)
        XCTAssertTrue(r.output.contains("restored the DNS servers of iPhone USB (Empty), left over from an earlier run\n"), r.output)
        XCTAssertTrue(r.output.hasSuffix("wifi=8.8.4.4 usb=Empty journal=none\n"), "the user's own change is kept: \(r.output)")
    }

    func testDnsServersOfAMissingServiceStayOnRecord() throws {
        let r = try run(Self.dnsSetup + """
        connect "iPhone USB"
        mv "$CONTROL_DIR/dns/iPhone USB" "$CONTROL_DIR/usb-away"
        restore_service_dns "iPhone USB" "$ORIG_DNS" || echo "kept=$(journal)"
        restore_leftover_dns
        echo "still=$(journal)"
        mv "$CONTROL_DIR/usb-away" "$CONTROL_DIR/dns/iPhone USB"
        restore_leftover_dns
        echo "usb=$(dns "iPhone USB") journal=$(journal)"
        """)
        XCTAssertTrue(r.output.contains("Warning: could not restore the DNS servers of iPhone USB (Empty)"), r.output)
        XCTAssertTrue(r.output.contains("kept=1\nstill=1\n"), r.output)
        XCTAssertTrue(r.output.hasSuffix("usb=Empty journal=none\n"), r.output)
    }

    func testASwitchWithinOneServiceLeavesItsDnsServersInPlace() throws {
        let r = try run(Self.dnsSetup + """
        remove_bypass_cidrs() { :; }
        flush_dns_cache() { :; }
        IFACE=""; GATEWAY=""; GATEWAY6=""; VPS_IP=203.0.113.9
        IFSCOPE_ROUTES_ADDED=0; IFSCOPE6_ROUTES_ADDED=0; BYPASS_ADDED=0; BYPASS6_ADDED=0
        connect Wi-Fi; SERVICE=Wi-Fi; DNS_CHANGED=1; HAS_ORIG_DNS=1
        CUR_SERVICE=Wi-Fi; remove_physical_bindings keep_vps
        echo "same=$(dns Wi-Fi) changed=$DNS_CHANGED"
        CUR_SERVICE="iPhone USB"; remove_physical_bindings keep_vps
        echo "other=$(dns Wi-Fi) changed=$DNS_CHANGED"
        connect Wi-Fi; DNS_CHANGED=1
        CUR_SERVICE=Wi-Fi; remove_physical_bindings
        echo "disconnect=$(dns Wi-Fi) changed=$DNS_CHANGED journal=$(journal)"
        """)
        XCTAssertEqual(r.output, """
        same=1.1.1.1 8.8.8.8 changed=1
        other=Empty changed=0
        disconnect=Empty changed=0 journal=none

        """)
    }

    // MARK: - Commands that hang (round 18)

    func testAHangingCommandIsGivenUpAndNamed() throws {
        // Round 18: one command hung during a Wi-Fi switch and held the helper for 105 s.
        let started = Date()
        let r = try run("""
        bounded 5 echo quick; echo "rc=$?"
        bounded 5 sh -c 'exit 3'; echo "rc=$?"
        bounded 1 sleep 30; echo "rc=$?"
        out="$(bounded 1 sleep 31)"; echo "captured=[$out] rc=$?"
        """)
        XCTAssertLessThan(Date().timeIntervalSince(started), 15, r.output)
        XCTAssertTrue(r.output.contains("quick\nrc=0\nrc=3\n"), r.output)
        XCTAssertTrue(r.output.contains("Warning: gave up on a command after 1 s: sleep 30\n"), r.output)
        XCTAssertTrue(r.output.contains("rc=124\n"), r.output)
        XCTAssertTrue(r.output.contains("captured=[] rc=124\n"), "the warning goes to the log, not the result: \(r.output)")
    }

    func testCommandsOfANetworkSwitchAreBounded() throws {
        let script = try String(contentsOf: Self.scriptURL, encoding: .utf8)
        for line in script.components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            for command in ["/usr/bin/dscacheutil ", "/usr/bin/killall ", "/sbin/ping ", "networksetup -list", "\"$NETWORKSETUP\" "]
            where line.contains(command) {
                XCTAssertTrue(line.contains("bounded "), line)
            }
        }
        XCTAssertTrue(script.contains("/sbin/ping -n "), "no name lookups")
    }

    func testDnsIsReadAndRestoredThroughTheJournal() throws {
        let script = try String(contentsOf: Self.scriptURL, encoding: .utf8)
        XCTAssertTrue(script.contains("load_tailscale_journal\nrestore_leftover_dns\n\nresolve_physical_network\n"),
                      "leftovers are restored before the first binding")
        XCTAssertEqual(script.components(separatedBy: "-getdnsservers").count, 2, "read in one place only")
        let cleanup = try XCTUnwrap(script.range(of: "\ncleanup() {")).upperBound
        let rest = String(script[cleanup...])
        let dns = try XCTUnwrap(rest.range(of: "\n    remove_physical_bindings\n")).lowerBound
        let hev = try XCTUnwrap(rest.range(of: #"kill -TERM "$HEV_PID""#)).lowerBound
        let tailscale = try XCTUnwrap(rest.range(of: "\n    restore_tailscale_magicdns\n")).lowerBound
        XCTAssertTrue(dns < hev && hev < tailscale, "a slow Tailscale CLI can delay neither DNS nor stopping hev")
    }

    // MARK: - Gateway ARP flush (round 12)

    /// `route -n monitor` text as the Mac printed it in round 12.
    private static func monitorMessage(type: String, pid: Int, flags: String, address: String) -> String {
        """
        got message of size 164 on Sun Dec  6 20:46:07 2026
        \(type): len 164, pid: \(pid), seq 1461, errno 0, ifscope 14, flags:<\(flags)>
        locks:  inits:\u{20}
        sockaddrs: <DST,GATEWAY,IFP,IFA>
         \(address) index: 14 70.42.d3.79.6f.b1 index: 14 en0:5e.19.c2.a7.de.3 192.168.110.64

        """
    }

    func testOnlyConfigdFlushingTheGatewaysArpEntryIsReported() throws {
        // Round 12: configd (pid 351) deleted the gateway's ARP entry each time a USB iPhone came
        // or went and on wake, and every time connects to the VPS then failed with ENETUNREACH.
        let flush = Self.monitorMessage(type: "RTM_DELETE: Delete Route", pid: 351,
                                        flags: "HOST,DONE,WASCLONED,IFSCOPE,CONDEMNED", address: "192.168.110.1")
        let kernelExpiry = Self.monitorMessage(type: "RTM_DELETE: Delete Route", pid: 0,
                                               flags: "HOST,DONE,WASCLONED,IFSCOPE", address: "192.168.110.1")
        let otherHost = Self.monitorMessage(type: "RTM_DELETE: Delete Route", pid: 351,
                                            flags: "HOST,DONE,WASCLONED,IFSCOPE,CONDEMNED", address: "192.168.110.9")
        let staticRoute = Self.monitorMessage(type: "RTM_DELETE: Delete Route", pid: 4242,
                                              flags: "GATEWAY,HOST,DONE,STATIC,CONDEMNED", address: "192.168.110.1")
        let added = Self.monitorMessage(type: "RTM_ADD: Add Route", pid: 351,
                                        flags: "UP,HOST,DONE,WASCLONED,IFSCOPE", address: "192.168.110.1")
        let afterSwitch = Self.monitorMessage(type: "RTM_DELETE: Delete Route", pid: 351,
                                              flags: "HOST,DONE,WASCLONED,IFSCOPE,CONDEMNED", address: "172.20.10.1")
        let input = workDir.appendingPathComponent("monitor.txt")
        try [kernelExpiry, otherHost, staticRoute, added, flush].joined().write(to: input, atomically: true, encoding: .utf8)
        let second = workDir.appendingPathComponent("monitor2.txt")
        try [flush, afterSwitch].joined().write(to: second, atomically: true, encoding: .utf8)

        let r = try run("""
        gwfile="\(workDir.path)/gateway"
        echo 192.168.110.1 > "$gwfile"
        echo "first: $(gateway_flush_events "$gwfile" < "\(input.path)" | tr '\n' ' ')"
        echo 172.20.10.1 > "$gwfile"
        echo "second: $(gateway_flush_events "$gwfile" < "\(second.path)" | tr '\n' ' ')"
        """)
        XCTAssertEqual(r.status, 0, r.output)
        XCTAssertTrue(r.output.contains("first: flush \n"),
                      "only configd's delete of the gateway's ARP entry counts: \(r.output)")
        XCTAssertTrue(r.output.contains("second: flush \n"),
                      "the gateway is read again at each event, so a network change moves the watch: \(r.output)")
    }

    func testTheGatewaysLearnedAndPinnedHardwareAddressesAreReadApart() throws {
        // `arp -n` on the Mac in round 15, with the pin beside the learned, scoped entry.
        let table = workDir.appendingPathComponent("arp.txt")
        try """
        ? (192.168.110.10) at 1:2:3:4:5:6 on en0 ifscope [ethernet]
        ? (192.168.110.1) at 70:42:d3:79:6f:b1 on en0 permanent [ethernet]
        ? (192.168.110.1) at 70:42:d3:79:6f:b2 on en0 ifscope [ethernet]
        ? (192.168.110.1) at 9:9:9:9:9:9 on en12 ifscope [ethernet]

        """.write(to: table, atomically: true, encoding: .utf8)
        let incomplete = workDir.appendingPathComponent("incomplete.txt")
        try "? (192.168.110.1) at (incomplete) on en0 ifscope [ethernet]\n"
            .write(to: incomplete, atomically: true, encoding: .utf8)

        let r = try run("""
        echo "learned=$(arp_mac_for 192.168.110.1 en0 learned < "\(table.path)")"
        echo "pinned=$(arp_mac_for 192.168.110.1 en0 pinned < "\(table.path)")"
        echo "other=$(arp_mac_for 192.168.110.1 en12 learned < "\(table.path)")"
        echo "none=$(arp_mac_for 192.168.110.1 en12 pinned < "\(table.path)")"
        echo "incomplete=$(arp_mac_for 192.168.110.1 en0 learned < "\(incomplete.path)")"
        """)
        XCTAssertEqual(r.status, 0, r.output)
        XCTAssertTrue(r.output.contains("learned=70:42:d3:79:6f:b2\n"), r.output)
        XCTAssertTrue(r.output.contains("pinned=70:42:d3:79:6f:b1\n"), r.output)
        XCTAssertTrue(r.output.contains("other=9:9:9:9:9:9\n"), "only the named interface counts: \(r.output)")
        XCTAssertTrue(r.output.contains("none=\n"), r.output)
        XCTAssertTrue(r.output.contains("incomplete=\n"), "an unresolved entry has no address: \(r.output)")
    }

    func testTheGatewaysArpEntryIsPinnedWhileConnected() throws {
        let script = try String(contentsOf: Self.scriptURL, encoding: .utf8)
        let loopStart = try XCTUnwrap(script.range(of: "NEXT_ROUTE_FOLLOWUP=0\nwhile true; do")).lowerBound
        let setup = String(script[..<loopStart])
        let body = String(script[loopStart...])
        XCTAssertTrue(setup.contains("echo \"$GATEWAY\" > \"$GATEWAY_FILE\"\npin_gateway_arp \"$IFACE\" \"$GATEWAY\"\n"),
                      "pinned before the watchdog starts")

        let cleanup = try XCTUnwrap(script.range(of: "cleanup() {"))
        XCTAssertTrue(script[cleanup.upperBound...].prefix(250).contains("stop_gateway_watch\n    unpin_gateway_arp\n"),
                      "the pin goes on disconnect")

        let handler = try XCTUnwrap(body.range(of: #"if [ "$GATEWAY_FLUSHED" -eq 1 ]; then"#)).lowerBound
        let followup = try XCTUnwrap(body.range(of: "\n    tick_vps_route_followup\n")).lowerBound
        let flush = String(body[handler..<followup])
        let check = try XCTUnwrap(flush.range(of: "check_gateway_pin")).lowerBound
        let pinned = try XCTUnwrap(flush.range(of: #"if [ "$PINNED_GATEWAY" = "$GATEWAY" ]; then"#)).lowerBound
        let readd = try XCTUnwrap(flush.range(of: "refresh_gateway_routes")).lowerBound
        XCTAssertTrue(check < pinned && pinned < readd,
                      "with the pin in place a flush leaves the VPS route alone; without it the routes are re-added")

        XCTAssertTrue(body.contains("if [ \"$PIN_CHECK_TICKS\" -ge \"$PIN_CHECK_EVERY\" ]; then\n        PIN_CHECK_TICKS=0\n        check_gateway_pin\n"),
                      "checked regularly, so a pin that disappears is set again")
        XCTAssertTrue(script.contains("PIN_CHECK_EVERY=20\n"))

        let change = try XCTUnwrap(body.range(of: "FORCE_NET_REFRESH=0\n            # The pin goes")).lowerBound
        let move = try XCTUnwrap(body.range(of: "switch_vps_bypass_route \"$CUR_IFACE\"")).lowerBound
        let unpin = String(body[change..<move])
        XCTAssertTrue(unpin.contains("\n            unpin_gateway_arp\n") && !unpin.contains("if ["),
                      "round 16: the pin goes before the VPS route moves on every rebuild, also when only the Mac's address changed: \(unpin)")
        XCTAssertTrue(body.contains("echo \"$GATEWAY\" > \"$GATEWAY_FILE\"\n            check_gateway_pin\n"),
                      "the new gateway is pinned after a network change")
    }

    func testAGatewayFlushReAddsTheRoutesAtOnceOnlyOnAnUnchangedNetwork() throws {
        // The main loop is not extracted; check the wiring in its text.
        let script = try String(contentsOf: Self.scriptURL, encoding: .utf8)
        let loopStart = try XCTUnwrap(script.range(of: "NEXT_ROUTE_FOLLOWUP=0\nwhile true; do")).lowerBound
        let setup = String(script[..<loopStart])
        let body = String(script[loopStart...])
        XCTAssertTrue(setup.contains("trap 'GATEWAY_FLUSHED=1' USR1\nstart_gateway_watch"),
                      "the signal is trapped before the watcher can send it")
        XCTAssertTrue(setup.contains(#"echo "$GATEWAY" > "$GATEWAY_FILE""#), "the watcher knows the first gateway")
        XCTAssertTrue(body.contains(#"echo "$GATEWAY" > "$GATEWAY_FILE""#), "and each new one after a network change")
        XCTAssertTrue(body.contains("    sleep \"$WATCHDOG_TICK\" &\n    wait $! 2>/dev/null\n"),
                      "the tick waits in the background so the signal ends it at once")

        let handler = try XCTUnwrap(body.range(of: #"if [ "$GATEWAY_FLUSHED" -eq 1 ]; then"#)).lowerBound
        let followup = try XCTUnwrap(body.range(of: "\n    tick_vps_route_followup\n")).lowerBound
        XCTAssertTrue(handler < followup, "the flush is handled first in each turn")
        let block = String(body[handler..<followup])
        XCTAssertTrue(block.contains("resolve_physical_network_quick"), block)
        XCTAssertTrue(block.contains(#"[ "$CUR_IFACE" = "$IFACE" ] && [ "$CUR_GATEWAY" = "$GATEWAY" ] && [ "$CUR_ADDR" = "$IFACE_ADDR" ]"#),
                      "the fast re-add only when the network is otherwise unchanged")
        XCTAssertTrue(block.contains("refresh_gateway_routes"), block)
        XCTAssertTrue(block.contains(#"NET_CHECK_TICKS="$NET_CHECK_EVERY""#), "otherwise the network check runs now")
        XCTAssertFalse(block.contains("network refresh complete"),
                       "that line makes the app start fresh workers; a flush must not trigger it")

        let refresh = try XCTUnwrap(script.range(of: "refresh_gateway_routes() {"))
        let refreshBody = String(script[refresh.upperBound...].prefix(400))
        XCTAssertTrue(refreshBody.hasPrefix("\n    switch_vps_bypass_route "), "the VPS route, which carries SSH, comes first")

        let cleanup = try XCTUnwrap(script.range(of: "cleanup() {"))
        XCTAssertTrue(script[cleanup.upperBound...].prefix(200).contains("stop_gateway_watch"),
                      "cleanup stops the watcher before it changes routes")
    }

    func testWatchdogChecksTheNetworkCheaplyAndReadsServicesOnlyOnAChange() throws {
        // Round 11: the helper's commands cost about 75 ms of CPU a second while idle, mostly
        // networksetup and the per-line greps run every 2 s. The loop text is checked here.
        let script = try String(contentsOf: Self.scriptURL, encoding: .utf8)
        let loop = try XCTUnwrap(script.range(of: "NEXT_ROUTE_FOLLOWUP=0\nwhile true; do")).lowerBound
        let body = String(script[loop...])
        let quick = try XCTUnwrap(body.range(of: "        resolve_physical_network_quick\n"))
        let full = try XCTUnwrap(body.range(of: "            resolve_physical_network\n"))
        XCTAssertTrue(quick.lowerBound < full.lowerBound, "the full read follows the quick one")
        let between = body[quick.upperBound..<full.lowerBound]
        XCTAssertTrue(between.contains(#"[ "$CUR_IFACE" != "$IFACE" ]"#) && between.contains(#"[ "$FORCE_NET_REFRESH" -eq 1 ]"#),
                      "the full read runs only on a change or a requested refresh")
        XCTAssertTrue(script.contains("WATCHDOG_TICK=0.5") && script.contains("NET_CHECK_EVERY=4"),
                      "a 0.5 s tick, and the network checked every 2 s as before")
        XCTAssertTrue(script.contains("ROUTE_FOLLOWUP_DELAY_TICKS=2"), "the VPS route follow-up still waits about 1 s")
        XCTAssertTrue(body.contains(#"sleep "$WATCHDOG_TICK""#))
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
