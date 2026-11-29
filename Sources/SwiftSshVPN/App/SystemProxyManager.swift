import Foundation

/// Outcome of one `networksetup` invocation.
struct ProxyCommandResult: Equatable {
    let status: Int32
    let stdout: String
    let stderr: String

    /// `networksetup` sometimes exits 0 while reporting `** Error: ...` on stdout, so a clean
    /// exit status alone does not mean the setting was applied.
    var succeeded: Bool {
        status == 0
            && !stdout.contains("** Error")
            && !stderr.contains("** Error")
    }

    var failureText: String {
        let combined = [stderr, stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        return combined.isEmpty ? "exit status \(status)" : combined
    }
}

/// Manages macOS System Proxy settings via `/usr/sbin/networksetup` (zero root privileges required)
/// and restores previous per-service proxy configuration cleanly on disconnect.
///
/// Settings are applied to **every** enabled network service rather than only the one that is
/// primary at connect time. A laptop that moves from Wi-Fi to Ethernet mid-session otherwise ends
/// up with an unproxied primary service while the UI still reports the VPN as connected.
final class SystemProxyManager {
    struct ProxyEndpointSnapshot: Equatable {
        let enabled: Bool
        let server: String
        let port: String
    }

    struct ServiceSnapshot: Equatable {
        let service: String
        let web: ProxyEndpointSnapshot
        let secureWeb: ProxyEndpointSnapshot
        let socks: ProxyEndpointSnapshot
        let autoProxyEnabled: Bool
        let autoProxyURL: String
        let bypassDomains: [String]
    }

    typealias Runner = ([String]) -> ProxyCommandResult

    private let runner: Runner
    private var snapshots: [ServiceSnapshot] = []
    private var activeServices: [String] = []

    /// `runner` is injected by tests; production uses `/usr/sbin/networksetup`.
    init(runner: Runner? = nil) {
        self.runner = runner ?? { args in Self.runProcess("/usr/sbin/networksetup", args) }
    }

    var appliedServicesDescription: String {
        activeServices.joined(separator: ", ")
    }

    var hasAppliedState: Bool { !snapshots.isEmpty }

    // MARK: - Apply

    func enable(
        socksPort: UInt16,
        httpPort: UInt16,
        bypassLAN: Bool,
        customBypassCIDRs: [String]
    ) throws {
        // A previous session whose restore never ran would otherwise be captured as the
        // "original" state, making our own proxy settings permanent for the user.
        if !snapshots.isEmpty {
            restore()
        }

        let services = enabledNetworkServices()
        guard !services.isEmpty else {
            throw NSError(
                domain: "SystemProxyManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No enabled network service found for System Proxy"]
            )
        }

        snapshots = services.map { captureSnapshot(for: $0) }
        activeServices = services

        let bypass = Self.bypassEntries(bypassLAN: bypassLAN, customBypassCIDRs: customBypassCIDRs)

        do {
            for svc in services {
                try applySettings(service: svc, socksPort: socksPort, httpPort: httpPort, bypass: bypass)
                try verifySettings(service: svc, socksPort: socksPort, httpPort: httpPort)
            }
        } catch {
            // Partial application is worse than none: undo everything captured above.
            restore()
            throw error
        }
    }

    /// Re-applies settings to services that are enabled now but were not configured at connect
    /// time, which happens when the machine gains or switches a network interface mid-session.
    /// Returns the services that were newly configured.
    @discardableResult
    func reapplyToNewServices(
        socksPort: UInt16,
        httpPort: UInt16,
        bypassLAN: Bool,
        customBypassCIDRs: [String]
    ) -> [String] {
        guard !snapshots.isEmpty else { return [] }
        let missing = enabledNetworkServices().filter { svc in
            !activeServices.contains(svc)
        }
        guard !missing.isEmpty else { return [] }

        let bypass = Self.bypassEntries(bypassLAN: bypassLAN, customBypassCIDRs: customBypassCIDRs)
        var configured: [String] = []
        for svc in missing {
            let snapshot = captureSnapshot(for: svc)
            do {
                try applySettings(service: svc, socksPort: socksPort, httpPort: httpPort, bypass: bypass)
                snapshots.append(snapshot)
                activeServices.append(svc)
                configured.append(svc)
            } catch {
                // Leave this service alone; the ones already configured keep working.
                continue
            }
        }
        return configured
    }

    private func applySettings(
        service svc: String,
        socksPort: UInt16,
        httpPort: UInt16,
        bypass: [String]
    ) throws {
        // Auto-proxy is switched off deliberately. A pre-existing PAC would otherwise take
        // precedence over the manual settings below, and the PAC this app serves ends its
        // fallback chain with DIRECT — which sends traffic outside the tunnel when the proxy
        // is unreachable. The bypass-domain list expresses the same exemptions.
        try run(["-setautoproxystate", svc, "off"], svc: svc)
        try run(["-setsocksfirewallproxy", svc, "127.0.0.1", "\(socksPort)"], svc: svc)
        try run(["-setsocksfirewallproxystate", svc, "on"], svc: svc)
        try run(["-setwebproxy", svc, "127.0.0.1", "\(httpPort)"], svc: svc)
        try run(["-setwebproxystate", svc, "on"], svc: svc)
        try run(["-setsecurewebproxy", svc, "127.0.0.1", "\(httpPort)"], svc: svc)
        try run(["-setsecurewebproxystate", svc, "on"], svc: svc)
        try run(["-setproxybypassdomains", svc] + bypass, svc: svc)
    }

    /// Reads the settings back so a silently ignored `networksetup` call cannot be reported as success.
    private func verifySettings(service svc: String, socksPort: UInt16, httpPort: UInt16) throws {
        let socks = Self.parseEndpoint(runner(["-getsocksfirewallproxy", svc]).stdout)
        guard socks.enabled, socks.server == "127.0.0.1", socks.port == "\(socksPort)" else {
            throw NSError(
                domain: "SystemProxyManager",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "SOCKS proxy did not take effect on \(svc)"]
            )
        }
        let web = Self.parseEndpoint(runner(["-getwebproxy", svc]).stdout)
        guard web.enabled, web.server == "127.0.0.1", web.port == "\(httpPort)" else {
            throw NSError(
                domain: "SystemProxyManager",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "HTTP proxy did not take effect on \(svc)"]
            )
        }
    }

    @discardableResult
    private func run(_ args: [String], svc: String) throws -> ProxyCommandResult {
        let result = runner(args)
        guard result.succeeded else {
            throw NSError(
                domain: "SystemProxyManager",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "networksetup \(args.first ?? "") failed on \(svc): \(result.failureText)"]
            )
        }
        return result
    }

    static func bypassEntries(bypassLAN: Bool, customBypassCIDRs: [String]) -> [String] {
        var bypass = ["localhost", "127.0.0.1", "::1", "*.local", "*.ts.net"]
        if bypassLAN {
            bypass.append(contentsOf: ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "100.64.0.0/10"])
        }
        for cidr in customBypassCIDRs {
            let clean = cidr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                bypass.append(clean)
            }
        }
        return bypass
    }

    // MARK: - Restore

    func restore() {
        guard !snapshots.isEmpty else { return }
        let saved = snapshots
        snapshots.removeAll()
        activeServices.removeAll()

        for snap in saved {
            for args in Self.restoreCommands(for: snap) {
                _ = runner(args)
            }
        }
    }

    /// Exact command sequence that returns one service to `snap`. Pure, so tests can assert the
    /// restore is complete and in a safe order without touching the system.
    static func restoreCommands(for snap: ServiceSnapshot) -> [[String]] {
        var cmds: [[String]] = []
        let svc = snap.service

        if snap.web.enabled && !snap.web.server.isEmpty && !snap.web.port.isEmpty {
            cmds.append(["-setwebproxy", svc, snap.web.server, snap.web.port])
        }
        cmds.append(["-setwebproxystate", svc, snap.web.enabled ? "on" : "off"])

        if snap.secureWeb.enabled && !snap.secureWeb.server.isEmpty && !snap.secureWeb.port.isEmpty {
            cmds.append(["-setsecurewebproxy", svc, snap.secureWeb.server, snap.secureWeb.port])
        }
        cmds.append(["-setsecurewebproxystate", svc, snap.secureWeb.enabled ? "on" : "off"])

        if snap.socks.enabled && !snap.socks.server.isEmpty && !snap.socks.port.isEmpty {
            cmds.append(["-setsocksfirewallproxy", svc, snap.socks.server, snap.socks.port])
        }
        cmds.append(["-setsocksfirewallproxystate", svc, snap.socks.enabled ? "on" : "off"])

        if snap.autoProxyEnabled && !snap.autoProxyURL.isEmpty {
            cmds.append(["-setautoproxyurl", svc, snap.autoProxyURL])
        }
        cmds.append(["-setautoproxystate", svc, snap.autoProxyEnabled ? "on" : "off"])

        if snap.bypassDomains.isEmpty {
            cmds.append(["-setproxybypassdomains", svc, "Empty"])
        } else {
            cmds.append(["-setproxybypassdomains", svc] + snap.bypassDomains)
        }
        return cmds
    }

    // MARK: - Service discovery

    /// Every enabled (non-asterisked) network service, ordered by the system service order.
    func enabledNetworkServices() -> [String] {
        Self.parseServiceOrder(runner(["-listnetworkserviceorder"]).stdout).map(\.service)
    }

    /// The service carrying the current default route, used for reporting.
    static func resolveActiveNetworkServices(
        orderOutput: String,
        routeOutput: String,
        netstatOutput: String
    ) -> [String] {
        let all = parseServiceOrder(orderOutput)
        guard let device = primaryDevice(routeOutput: routeOutput, netstatOutput: netstatOutput),
              let match = all.first(where: { $0.device == device }) else {
            return all.first.map { [$0.service] } ?? []
        }
        return [match.service]
    }

    static func primaryDevice(routeOutput: String, netstatOutput: String) -> String? {
        for line in routeOutput.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("interface:") {
                let dev = trimmed.replacingOccurrences(of: "interface:", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if isPhysicalDevice(dev) {
                    return dev
                }
                break
            }
        }
        for line in netstatOutput.split(separator: "\n") {
            let cols = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if cols.count >= 4, cols[0] == "default", isPhysicalDevice(cols[3]) {
                return cols[3]
            }
        }
        return nil
    }

    private static func isPhysicalDevice(_ dev: String) -> Bool {
        !dev.isEmpty
            && !dev.hasPrefix("utun")
            && !dev.hasPrefix("lo")
            && !dev.hasPrefix("gif")
            && !dev.hasPrefix("stf")
    }

    /// Parses `networksetup -listnetworkserviceorder`. Services disabled in Network preferences are
    /// prefixed with `*` and skipped.
    static func parseServiceOrder(_ output: String) -> [(service: String, device: String)] {
        var all: [(service: String, device: String)] = []
        var candidate: String?
        for line in output.split(separator: "\n") {
            let str = String(line)
            if let range = str.range(of: #"^\(\d+\)\s+"#, options: .regularExpression) {
                let name = String(str[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                candidate = name.hasPrefix("*") ? nil : name
            } else if let c = candidate,
                      let devRange = str.range(of: "Device: "),
                      let close = str[devRange.upperBound...].firstIndex(of: ")") {
                all.append((c, String(str[devRange.upperBound..<close])))
                candidate = nil
            }
        }
        return all
    }

    // MARK: - Snapshot parsing

    private func captureSnapshot(for service: String) -> ServiceSnapshot {
        Self.parseSnapshot(
            service: service,
            web: runner(["-getwebproxy", service]).stdout,
            secureWeb: runner(["-getsecurewebproxy", service]).stdout,
            socks: runner(["-getsocksfirewallproxy", service]).stdout,
            autoProxy: runner(["-getautoproxyurl", service]).stdout,
            bypass: runner(["-getproxybypassdomains", service]).stdout
        )
    }

    static func parseSnapshot(
        service: String,
        web: String,
        secureWeb: String,
        socks: String,
        autoProxy: String,
        bypass: String
    ) -> ServiceSnapshot {
        var pacEnabled = false
        var pacUrl = ""
        for line in autoProxy.split(separator: "\n") {
            let s = String(line)
            if s.hasPrefix("Enabled:") {
                pacEnabled = s.localizedCaseInsensitiveContains("Yes")
            } else if s.hasPrefix("URL:") {
                let val = s.dropFirst("URL:".count).trimmingCharacters(in: .whitespaces)
                if val != "(null)" { pacUrl = val }
            }
        }

        var bypassDomains: [String] = []
        if !bypass.localizedCaseInsensitiveContains("There aren't any bypass domains") {
            bypassDomains = bypass
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        return ServiceSnapshot(
            service: service,
            web: parseEndpoint(web),
            secureWeb: parseEndpoint(secureWeb),
            socks: parseEndpoint(socks),
            autoProxyEnabled: pacEnabled,
            autoProxyURL: pacUrl,
            bypassDomains: bypassDomains
        )
    }

    static func parseEndpoint(_ output: String) -> ProxyEndpointSnapshot {
        var enabled = false
        var server = ""
        var port = ""
        for line in output.split(separator: "\n") {
            let s = String(line)
            if s.hasPrefix("Enabled:") {
                enabled = s.localizedCaseInsensitiveContains("Yes")
            } else if s.hasPrefix("Server:") {
                let val = s.dropFirst("Server:".count).trimmingCharacters(in: .whitespaces)
                if val != "(null)" { server = val }
            } else if s.hasPrefix("Port:") {
                let val = s.dropFirst("Port:".count).trimmingCharacters(in: .whitespaces)
                if val != "0" { port = val }
            }
        }
        return ProxyEndpointSnapshot(enabled: enabled, server: server, port: port)
    }

    // MARK: - Process execution

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Data()
        func set(_ data: Data) { lock.withLock { value = data } }
        func get() -> Data { lock.withLock { value } }
    }

    static func runProcess(_ exe: String, _ args: [String]) -> ProxyCommandResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return ProxyCommandResult(status: -1, stdout: "", stderr: error.localizedDescription)
        }

        // Drain both pipes concurrently so neither can fill its buffer and deadlock the child.
        let errBox = OutputBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        group.wait()

        return ProxyCommandResult(
            status: proc.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errBox.get(), encoding: .utf8) ?? ""
        )
    }

    /// Reports the service carrying the default route, for log messages.
    static func resolveActiveNetworkServices() -> [String] {
        resolveActiveNetworkServices(
            orderOutput: runProcess("/usr/sbin/networksetup", ["-listnetworkserviceorder"]).stdout,
            routeOutput: runProcess("/sbin/route", ["-n", "get", "default"]).stdout,
            netstatOutput: runProcess("/usr/sbin/netstat", ["-rn", "-f", "inet"]).stdout
        )
    }
}
