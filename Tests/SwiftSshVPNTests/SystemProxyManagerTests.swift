import XCTest
@testable import SwiftSshVPN

/// Records every `networksetup` invocation and replays canned output, so apply/verify/restore
/// behaviour can be asserted without touching real network services.
private final class FakeNetworkSetup {
    var calls: [[String]] = []
    /// Argument prefixes (e.g. `-setwebproxystate`) that should fail, and how.
    var failing: [String: ProxyCommandResult] = [:]
    /// Services considered enabled, in order, with their devices.
    var services: [(service: String, device: String)] = [("Wi-Fi", "en0")]
    /// Current per-service state the `-get*` queries report back.
    var state: [String: [String: String]] = [:]
    /// When false, `-get*` queries report the pre-existing state rather than what was applied,
    /// simulating a `networksetup` call that reports success but does not take effect.
    var applyTakesEffect = true

    func run(_ args: [String]) -> ProxyCommandResult {
        calls.append(args)
        guard let verb = args.first else {
            return ProxyCommandResult(status: 1, stdout: "", stderr: "no verb")
        }
        if let failure = failing[verb] {
            return failure
        }

        switch verb {
        case "-listnetworkserviceorder":
            var out = "An asterisk (*) denotes that a network service is disabled.\n"
            for (idx, entry) in services.enumerated() {
                out += "(\(idx + 1)) \(entry.service)\n"
                out += "(Hardware Port: \(entry.service), Device: \(entry.device))\n"
            }
            return ProxyCommandResult(status: 0, stdout: out, stderr: "")

        case "-setwebproxy", "-setsecurewebproxy", "-setsocksfirewallproxy":
            guard args.count >= 4 else { return ProxyCommandResult(status: 1, stdout: "", stderr: "bad args") }
            if applyTakesEffect {
                setValue(service: args[1], key: verb + ".server", value: args[2])
                setValue(service: args[1], key: verb + ".port", value: args[3])
            }
            return .ok

        case "-setwebproxystate", "-setsecurewebproxystate", "-setsocksfirewallproxystate", "-setautoproxystate":
            guard args.count >= 3 else { return ProxyCommandResult(status: 1, stdout: "", stderr: "bad args") }
            if applyTakesEffect {
                setValue(service: args[1], key: verb, value: args[2])
            }
            return .ok

        case "-getwebproxy", "-getsecurewebproxy", "-getsocksfirewallproxy":
            let svc = args.count >= 2 ? args[1] : ""
            let setVerb = verb.replacingOccurrences(of: "-get", with: "-set")
            let enabled = value(service: svc, key: setVerb + "state") ?? "off"
            let server = value(service: svc, key: setVerb + ".server") ?? ""
            let port = value(service: svc, key: setVerb + ".port") ?? "0"
            return ProxyCommandResult(
                status: 0,
                stdout: "Enabled: \(enabled == "on" ? "Yes" : "No")\nServer: \(server.isEmpty ? "(null)" : server)\nPort: \(port)\n",
                stderr: ""
            )

        case "-getautoproxyurl":
            let svc = args.count >= 2 ? args[1] : ""
            let enabled = value(service: svc, key: "-setautoproxystate") ?? "off"
            let url = value(service: svc, key: "-setautoproxyurl") ?? "(null)"
            return ProxyCommandResult(
                status: 0,
                stdout: "URL: \(url)\nEnabled: \(enabled == "on" ? "Yes" : "No")\n",
                stderr: ""
            )

        case "-getproxybypassdomains":
            let svc = args.count >= 2 ? args[1] : ""
            let stored = value(service: svc, key: "-setproxybypassdomains") ?? ""
            if stored.isEmpty {
                return ProxyCommandResult(status: 0, stdout: "There aren't any bypass domains set on Wi-Fi.\n", stderr: "")
            }
            return ProxyCommandResult(status: 0, stdout: stored.replacingOccurrences(of: " ", with: "\n") + "\n", stderr: "")

        case "-setproxybypassdomains", "-setautoproxyurl":
            guard args.count >= 3 else { return ProxyCommandResult(status: 1, stdout: "", stderr: "bad args") }
            if applyTakesEffect {
                setValue(service: args[1], key: verb, value: args.dropFirst(2).joined(separator: " "))
            }
            return .ok

        default:
            return .ok
        }
    }

    private func setValue(service: String, key: String, value: String) {
        state[service, default: [:]][key] = value
    }

    private func value(service: String, key: String) -> String? {
        state[service]?[key]
    }

    func calls(withVerb verb: String) -> [[String]] {
        calls.filter { $0.first == verb }
    }

    func servicesTouched(byVerb verb: String) -> Set<String> {
        Set(calls(withVerb: verb).compactMap { $0.count >= 2 ? $0[1] : nil })
    }
}

private extension ProxyCommandResult {
    static let ok = ProxyCommandResult(status: 0, stdout: "", stderr: "")
}

final class SystemProxyManagerTests: XCTestCase {
    func testCommandResultTreatsInlineNetworksetupErrorAsFailure() {
        XCTAssertTrue(ProxyCommandResult(status: 0, stdout: "", stderr: "").succeeded)
        XCTAssertFalse(ProxyCommandResult(status: 1, stdout: "", stderr: "").succeeded)
        // networksetup exits 0 while printing this, which the old implementation treated as success.
        XCTAssertFalse(ProxyCommandResult(status: 0, stdout: "** Error: The parameters were not valid.", stderr: "").succeeded)
        XCTAssertFalse(ProxyCommandResult(status: 0, stdout: "", stderr: "** Error: boom").succeeded)
        XCTAssertEqual(ProxyCommandResult(status: 3, stdout: "", stderr: "").failureText, "exit status 3")
        XCTAssertEqual(ProxyCommandResult(status: 1, stdout: "bad", stderr: "worse").failureText, "worse / bad")
    }

    func testEnableAppliesToEveryEnabledServiceNotJustThePrimary() throws {
        let fake = FakeNetworkSetup()
        fake.services = [("Wi-Fi", "en0"), ("Ethernet", "en7")]
        let manager = SystemProxyManager(runner: fake.run)

        try manager.enable(socksPort: 1088, httpPort: 1090, bypassLAN: true, customBypassCIDRs: [])

        XCTAssertEqual(fake.servicesTouched(byVerb: "-setsocksfirewallproxy"), ["Wi-Fi", "Ethernet"])
        XCTAssertEqual(fake.servicesTouched(byVerb: "-setwebproxy"), ["Wi-Fi", "Ethernet"])
        XCTAssertEqual(manager.appliedServicesDescription, "Wi-Fi, Ethernet")
    }

    func testEnableDisablesPreExistingAutoProxySoManualSettingsWin() throws {
        let fake = FakeNetworkSetup()
        fake.state["Wi-Fi"] = ["-setautoproxystate": "on", "-setautoproxyurl": "http://corp/proxy.pac"]
        let manager = SystemProxyManager(runner: fake.run)

        try manager.enable(socksPort: 1088, httpPort: 1090, bypassLAN: false, customBypassCIDRs: [])

        let offCalls = fake.calls(withVerb: "-setautoproxystate").filter { $0.last == "off" }
        XCTAssertFalse(offCalls.isEmpty, "a pre-existing PAC would otherwise override the manual proxies")
        // And the app must not install its own PAC as the system auto-proxy.
        XCTAssertTrue(fake.calls(withVerb: "-setautoproxyurl").isEmpty)

        manager.restore()
        let restored = fake.calls(withVerb: "-setautoproxyurl")
        XCTAssertEqual(restored.first?.last, "http://corp/proxy.pac", "the user's own PAC must come back")
        XCTAssertEqual(fake.calls(withVerb: "-setautoproxystate").last?.last, "on")
    }

    func testEnableRollsBackEverythingWhenOneCallFails() {
        let fake = FakeNetworkSetup()
        fake.services = [("Wi-Fi", "en0"), ("Ethernet", "en7")]
        fake.state["Wi-Fi"] = [
            "-setwebproxystate": "on",
            "-setwebproxy.server": "10.0.0.9",
            "-setwebproxy.port": "3128"
        ]
        fake.failing["-setsecurewebproxystate"] = ProxyCommandResult(status: 1, stdout: "", stderr: "** Error: nope")
        let manager = SystemProxyManager(runner: fake.run)

        XCTAssertThrowsError(try manager.enable(socksPort: 1088, httpPort: 1090, bypassLAN: false, customBypassCIDRs: []))
        XCTAssertFalse(manager.hasAppliedState, "a failed enable must not leave state to restore later")

        // The user's original Wi-Fi web proxy must have been put back.
        let webRestores = fake.calls(withVerb: "-setwebproxy").filter { $0.count >= 4 && $0[2] == "10.0.0.9" }
        XCTAssertFalse(webRestores.isEmpty, "original proxy must be restored after a partial apply")
        XCTAssertEqual(fake.calls(withVerb: "-setsocksfirewallproxystate").last?.last, "off")
    }

    func testEnableFailsWhenSettingsDoNotTakeEffect() {
        let fake = FakeNetworkSetup()
        fake.applyTakesEffect = false
        let manager = SystemProxyManager(runner: fake.run)

        XCTAssertThrowsError(
            try manager.enable(socksPort: 1088, httpPort: 1090, bypassLAN: false, customBypassCIDRs: [])
        ) { error in
            XCTAssertTrue(
                error.localizedDescription.contains("did not take effect"),
                "verification must catch a silently ignored networksetup call, got: \(error.localizedDescription)"
            )
        }
        XCTAssertFalse(manager.hasAppliedState)
    }

    func testEnableThrowsWhenNoServiceIsEnabled() {
        let fake = FakeNetworkSetup()
        fake.services = []
        let manager = SystemProxyManager(runner: fake.run)
        XCTAssertThrowsError(try manager.enable(socksPort: 1088, httpPort: 1090, bypassLAN: false, customBypassCIDRs: []))
    }

    func testSecondEnableRestoresFirstSoOwnSettingsAreNeverCapturedAsOriginal() throws {
        let fake = FakeNetworkSetup()
        fake.state["Wi-Fi"] = [
            "-setsocksfirewallproxystate": "on",
            "-setsocksfirewallproxy.server": "10.1.1.1",
            "-setsocksfirewallproxy.port": "9050"
        ]
        let manager = SystemProxyManager(runner: fake.run)

        try manager.enable(socksPort: 1088, httpPort: 1090, bypassLAN: false, customBypassCIDRs: [])
        // A reconnect that forgot to restore first would snapshot 127.0.0.1:1088 as "original".
        try manager.enable(socksPort: 2088, httpPort: 2090, bypassLAN: false, customBypassCIDRs: [])
        manager.restore()

        let socksRestores = fake.calls(withVerb: "-setsocksfirewallproxy").filter { $0.count >= 4 && $0[2] == "10.1.1.1" }
        XCTAssertFalse(socksRestores.isEmpty, "the user's real original SOCKS proxy must survive a reconnect")
        XCTAssertFalse(
            fake.calls(withVerb: "-setsocksfirewallproxy").last.map { $0.count >= 4 && $0[3] == "1088" } ?? false,
            "must not restore our own proxy port as if it were the user's"
        )
    }

    func testReapplyConfiguresServicesThatAppearMidSession() throws {
        let fake = FakeNetworkSetup()
        fake.services = [("Wi-Fi", "en0")]
        let manager = SystemProxyManager(runner: fake.run)
        try manager.enable(socksPort: 1088, httpPort: 1090, bypassLAN: false, customBypassCIDRs: [])

        // User docks the laptop; Ethernet becomes an enabled service and takes the default route.
        fake.services = [("Wi-Fi", "en0"), ("Ethernet", "en7")]
        let added = manager.reapplyToNewServices(socksPort: 1088, httpPort: 1090, bypassLAN: false, customBypassCIDRs: [])

        XCTAssertEqual(added, ["Ethernet"])
        XCTAssertTrue(fake.servicesTouched(byVerb: "-setsocksfirewallproxy").contains("Ethernet"))
        XCTAssertEqual(manager.appliedServicesDescription, "Wi-Fi, Ethernet")

        // Restoring must now cover the service added later, too.
        fake.calls.removeAll()
        manager.restore()
        XCTAssertEqual(fake.servicesTouched(byVerb: "-setsocksfirewallproxystate"), ["Wi-Fi", "Ethernet"])
    }

    func testReapplyIsANoOpWithoutAppliedStateOrNewServices() throws {
        let fake = FakeNetworkSetup()
        let idle = SystemProxyManager(runner: fake.run)
        XCTAssertEqual(idle.reapplyToNewServices(socksPort: 1, httpPort: 2, bypassLAN: false, customBypassCIDRs: []), [])

        try idle.enable(socksPort: 1088, httpPort: 1090, bypassLAN: false, customBypassCIDRs: [])
        XCTAssertEqual(idle.reapplyToNewServices(socksPort: 1088, httpPort: 1090, bypassLAN: false, customBypassCIDRs: []), [])
    }

    func testRestoreIsIdempotentAndClearsState() throws {
        let fake = FakeNetworkSetup()
        let manager = SystemProxyManager(runner: fake.run)
        try manager.enable(socksPort: 1088, httpPort: 1090, bypassLAN: false, customBypassCIDRs: [])
        XCTAssertTrue(manager.hasAppliedState)

        manager.restore()
        XCTAssertFalse(manager.hasAppliedState)
        fake.calls.removeAll()
        manager.restore()
        XCTAssertTrue(fake.calls.isEmpty, "a second restore must not re-issue commands")
    }

    func testRestoreCommandsReturnDisabledProxiesToOffAndEmptyBypass() {
        let snap = SystemProxyManager.ServiceSnapshot(
            service: "Wi-Fi",
            web: .init(enabled: false, server: "", port: ""),
            secureWeb: .init(enabled: false, server: "", port: ""),
            socks: .init(enabled: false, server: "", port: ""),
            autoProxyEnabled: false,
            autoProxyURL: "",
            bypassDomains: []
        )
        let cmds = SystemProxyManager.restoreCommands(for: snap)

        XCTAssertTrue(cmds.contains(["-setwebproxystate", "Wi-Fi", "off"]))
        XCTAssertTrue(cmds.contains(["-setsecurewebproxystate", "Wi-Fi", "off"]))
        XCTAssertTrue(cmds.contains(["-setsocksfirewallproxystate", "Wi-Fi", "off"]))
        XCTAssertTrue(cmds.contains(["-setautoproxystate", "Wi-Fi", "off"]))
        XCTAssertTrue(cmds.contains(["-setproxybypassdomains", "Wi-Fi", "Empty"]))
        // Nothing may set a server when the snapshot had none.
        XCTAssertFalse(cmds.contains { $0.first == "-setwebproxy" })
        XCTAssertFalse(cmds.contains { $0.first == "-setautoproxyurl" })
    }

    func testRestoreCommandsPreserveEnabledEndpoints() {
        let snap = SystemProxyManager.ServiceSnapshot(
            service: "Ethernet",
            web: .init(enabled: true, server: "proxy.corp", port: "8080"),
            secureWeb: .init(enabled: true, server: "proxy.corp", port: "8443"),
            socks: .init(enabled: false, server: "", port: ""),
            autoProxyEnabled: true,
            autoProxyURL: "http://corp/p.pac",
            bypassDomains: ["*.corp", "10.0.0.0/8"]
        )
        let cmds = SystemProxyManager.restoreCommands(for: snap)

        XCTAssertTrue(cmds.contains(["-setwebproxy", "Ethernet", "proxy.corp", "8080"]))
        XCTAssertTrue(cmds.contains(["-setsecurewebproxy", "Ethernet", "proxy.corp", "8443"]))
        XCTAssertTrue(cmds.contains(["-setautoproxyurl", "Ethernet", "http://corp/p.pac"]))
        XCTAssertTrue(cmds.contains(["-setproxybypassdomains", "Ethernet", "*.corp", "10.0.0.0/8"]))
        // Server must be set before the state is switched on.
        let serverIdx = cmds.firstIndex { $0.first == "-setwebproxy" }
        let stateIdx = cmds.firstIndex { $0.first == "-setwebproxystate" }
        XCTAssertNotNil(serverIdx)
        XCTAssertNotNil(stateIdx)
        XCTAssertLessThan(serverIdx!, stateIdx!)
    }

    func testParseServiceOrderSkipsDisabledServices() {
        let output = """
        An asterisk (*) denotes that a network service is disabled.
        (1) Wi-Fi
        (Hardware Port: Wi-Fi, Device: en0)

        (2) *Thunderbolt Bridge
        (Hardware Port: Thunderbolt Bridge, Device: bridge0)

        (3) Ethernet
        (Hardware Port: Ethernet, Device: en7)
        """
        let parsed = SystemProxyManager.parseServiceOrder(output)
        XCTAssertEqual(parsed.map(\.service), ["Wi-Fi", "Ethernet"])
        XCTAssertEqual(parsed.map(\.device), ["en0", "en7"])
    }

    func testPrimaryDeviceIgnoresTunnelInterfaces() {
        let viaRoute = SystemProxyManager.primaryDevice(
            routeOutput: "   route to: default\n  interface: en7\n",
            netstatOutput: ""
        )
        XCTAssertEqual(viaRoute, "en7")

        // While the VPN is up the default route points at utun; fall through to netstat.
        let viaNetstat = SystemProxyManager.primaryDevice(
            routeOutput: "  interface: utun4\n",
            netstatOutput: "default            link#14            UCSg          utun4\ndefault            192.168.1.1        UGScg           en0\n"
        )
        XCTAssertEqual(viaNetstat, "en0")

        XCTAssertNil(SystemProxyManager.primaryDevice(routeOutput: "", netstatOutput: ""))
    }

    func testResolveActiveNetworkServicesMatchesPrimaryDevice() {
        let order = """
        (1) Wi-Fi
        (Hardware Port: Wi-Fi, Device: en0)
        (2) Ethernet
        (Hardware Port: Ethernet, Device: en7)
        """
        XCTAssertEqual(
            SystemProxyManager.resolveActiveNetworkServices(
                orderOutput: order,
                routeOutput: "  interface: en7\n",
                netstatOutput: ""
            ),
            ["Ethernet"]
        )
        // Unknown device falls back to the highest-priority service.
        XCTAssertEqual(
            SystemProxyManager.resolveActiveNetworkServices(
                orderOutput: order,
                routeOutput: "",
                netstatOutput: ""
            ),
            ["Wi-Fi"]
        )
    }

    func testParseEndpointAndSnapshot() {
        let endpoint = SystemProxyManager.parseEndpoint("Enabled: Yes\nServer: 127.0.0.1\nPort: 1088\n")
        XCTAssertEqual(endpoint, .init(enabled: true, server: "127.0.0.1", port: "1088"))

        let empty = SystemProxyManager.parseEndpoint("Enabled: No\nServer: (null)\nPort: 0\n")
        XCTAssertEqual(empty, .init(enabled: false, server: "", port: ""))

        let snap = SystemProxyManager.parseSnapshot(
            service: "Wi-Fi",
            web: "Enabled: Yes\nServer: a\nPort: 1\n",
            secureWeb: "Enabled: No\nServer: (null)\nPort: 0\n",
            socks: "Enabled: No\nServer: (null)\nPort: 0\n",
            autoProxy: "URL: (null)\nEnabled: No\n",
            bypass: "There aren't any bypass domains set on Wi-Fi.\n"
        )
        XCTAssertEqual(snap.service, "Wi-Fi")
        XCTAssertTrue(snap.web.enabled)
        XCTAssertFalse(snap.autoProxyEnabled)
        XCTAssertEqual(snap.autoProxyURL, "")
        XCTAssertEqual(snap.bypassDomains, [])

        let withBypass = SystemProxyManager.parseSnapshot(
            service: "Wi-Fi",
            web: "", secureWeb: "", socks: "",
            autoProxy: "URL: http://x/p.pac\nEnabled: Yes\n",
            bypass: "*.corp\n10.0.0.0/8\n"
        )
        XCTAssertTrue(withBypass.autoProxyEnabled)
        XCTAssertEqual(withBypass.autoProxyURL, "http://x/p.pac")
        XCTAssertEqual(withBypass.bypassDomains, ["*.corp", "10.0.0.0/8"])
    }

    func testBypassEntriesIncludeLanAndCustomCIDRs() {
        let minimal = SystemProxyManager.bypassEntries(bypassLAN: false, customBypassCIDRs: [])
        XCTAssertEqual(minimal, ["localhost", "127.0.0.1", "::1", "*.local", "*.ts.net"])

        let full = SystemProxyManager.bypassEntries(bypassLAN: true, customBypassCIDRs: [" 203.0.113.0/24 ", "", "  "])
        XCTAssertTrue(full.contains("10.0.0.0/8"))
        XCTAssertTrue(full.contains("100.64.0.0/10"))
        XCTAssertTrue(full.contains("203.0.113.0/24"), "custom CIDRs must be trimmed and kept")
        XCTAssertFalse(full.contains(""))
    }
}
