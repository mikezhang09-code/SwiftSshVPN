import Foundation

/// Manages macOS System Proxy settings via `/usr/sbin/networksetup` (zero root privileges required)
/// and restores previous per-service proxy configuration cleanly on disconnect.
final class SystemProxyManager {
    private struct ProxyEndpointSnapshot {
        let enabled: Bool
        let server: String
        let port: String
    }

    private struct ServiceSnapshot {
        let service: String
        let web: ProxyEndpointSnapshot
        let secureWeb: ProxyEndpointSnapshot
        let socks: ProxyEndpointSnapshot
        let autoProxyEnabled: Bool
        let autoProxyURL: String
        let bypassDomains: [String]
    }

    private var snapshots: [ServiceSnapshot] = []
    private var activeServices: [String] = []

    var appliedServicesDescription: String {
        activeServices.joined(separator: ", ")
    }

    func enable(
        socksPort: UInt16,
        httpPort: UInt16,
        bypassLAN: Bool,
        customBypassCIDRs: [String]
    ) throws {
        let services = Self.resolveActiveNetworkServices()
        guard !services.isEmpty else {
            throw NSError(
                domain: "SystemProxyManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No active network service found for System Proxy"]
            )
        }

        snapshots = services.map { Self.captureSnapshot(for: $0) }
        activeServices = services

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

        for svc in services {
            Self.runNetworkSetup(["-setsocksfirewallproxy", svc, "127.0.0.1", "\(socksPort)"])
            Self.runNetworkSetup(["-setsocksfirewallproxystate", svc, "on"])
            Self.runNetworkSetup(["-setwebproxy", svc, "127.0.0.1", "\(httpPort)"])
            Self.runNetworkSetup(["-setwebproxystate", svc, "on"])
            Self.runNetworkSetup(["-setsecurewebproxy", svc, "127.0.0.1", "\(httpPort)"])
            Self.runNetworkSetup(["-setsecurewebproxystate", svc, "on"])
            Self.runNetworkSetup(["-setautoproxyurl", svc, "http://127.0.0.1:\(httpPort)/proxy.pac"])
            Self.runNetworkSetup(["-setautoproxystate", svc, "on"])
            Self.runNetworkSetup(["-setproxybypassdomains", svc] + bypass)
        }
    }

    func restore() {
        guard !snapshots.isEmpty else { return }
        let saved = snapshots
        snapshots.removeAll()
        activeServices.removeAll()

        for snap in saved {
            if snap.web.enabled && !snap.web.server.isEmpty && !snap.web.port.isEmpty {
                Self.runNetworkSetup(["-setwebproxy", snap.service, snap.web.server, snap.web.port])
            }
            Self.runNetworkSetup(["-setwebproxystate", snap.service, snap.web.enabled ? "on" : "off"])

            if snap.secureWeb.enabled && !snap.secureWeb.server.isEmpty && !snap.secureWeb.port.isEmpty {
                Self.runNetworkSetup(["-setsecurewebproxy", snap.service, snap.secureWeb.server, snap.secureWeb.port])
            }
            Self.runNetworkSetup(["-setsecurewebproxystate", snap.service, snap.secureWeb.enabled ? "on" : "off"])

            if snap.socks.enabled && !snap.socks.server.isEmpty && !snap.socks.port.isEmpty {
                Self.runNetworkSetup(["-setsocksfirewallproxy", snap.service, snap.socks.server, snap.socks.port])
            }
            Self.runNetworkSetup(["-setsocksfirewallproxystate", snap.service, snap.socks.enabled ? "on" : "off"])

            if snap.autoProxyEnabled && !snap.autoProxyURL.isEmpty {
                Self.runNetworkSetup(["-setautoproxyurl", snap.service, snap.autoProxyURL])
            }
            Self.runNetworkSetup(["-setautoproxystate", snap.service, snap.autoProxyEnabled ? "on" : "off"])

            if snap.bypassDomains.isEmpty {
                Self.runNetworkSetup(["-setproxybypassdomains", snap.service, "Empty"])
            } else {
                Self.runNetworkSetup(["-setproxybypassdomains", snap.service] + snap.bypassDomains)
            }
        }
    }

    // MARK: - networksetup helpers

    static func resolveActiveNetworkServices() -> [String] {
        let routeOut = runCommand("/sbin/route", ["-n", "get", "default"])
        var primaryDevice: String?
        for line in routeOut.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("interface:") {
                let dev = trimmed.replacingOccurrences(of: "interface:", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if !dev.hasPrefix("utun") && !dev.hasPrefix("lo") && !dev.hasPrefix("gif") && !dev.hasPrefix("stf") {
                    primaryDevice = dev
                }
                break
            }
        }
        if primaryDevice == nil {
            let netstatOut = runCommand("/usr/sbin/netstat", ["-rn", "-f", "inet"])
            for line in netstatOut.split(separator: "\n") {
                let cols = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if cols.count >= 4, cols[0] == "default",
                   !cols[3].hasPrefix("utun"), !cols[3].hasPrefix("lo"),
                   !cols[3].hasPrefix("gif"), !cols[3].hasPrefix("stf") {
                    primaryDevice = cols[3]
                    break
                }
            }
        }

        let orderOut = runCommand("/usr/sbin/networksetup", ["-listnetworkserviceorder"])
        var allEnabled: [(service: String, device: String)] = []
        var candidate: String?
        for line in orderOut.split(separator: "\n") {
            let str = String(line)
            if let range = str.range(of: #"^\(\d+\)\s+"#, options: .regularExpression) {
                let name = String(str[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                candidate = name.hasPrefix("*") ? nil : name
            } else if let c = candidate, let devRange = str.range(of: "Device: "), let close = str[devRange.upperBound...].firstIndex(of: ")") {
                let dev = String(str[devRange.upperBound..<close])
                allEnabled.append((c, dev))
                candidate = nil
            }
        }

        if let primaryDevice, let match = allEnabled.first(where: { $0.device == primaryDevice }) {
            return [match.service]
        }
        return allEnabled.first.map { [$0.service] } ?? []
    }

    private static func captureSnapshot(for service: String) -> ServiceSnapshot {
        let web = parseEndpoint(runNetworkSetup(["-getwebproxy", service]))
        let secureWeb = parseEndpoint(runNetworkSetup(["-getsecurewebproxy", service]))
        let socks = parseEndpoint(runNetworkSetup(["-getsocksfirewallproxy", service]))

        let pacOut = runNetworkSetup(["-getautoproxyurl", service])
        var pacEnabled = false
        var pacUrl = ""
        for line in pacOut.split(separator: "\n") {
            let s = String(line)
            if s.hasPrefix("Enabled:") {
                pacEnabled = s.localizedCaseInsensitiveContains("Yes")
            } else if s.hasPrefix("URL:") {
                let val = s.dropFirst("URL:".count).trimmingCharacters(in: .whitespaces)
                if val != "(null)" { pacUrl = val }
            }
        }

        let bypassOut = runNetworkSetup(["-getproxybypassdomains", service])
        var bypass: [String] = []
        if !bypassOut.localizedCaseInsensitiveContains("There aren't any bypass domains") {
            bypass = bypassOut
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        return ServiceSnapshot(
            service: service,
            web: web,
            secureWeb: secureWeb,
            socks: socks,
            autoProxyEnabled: pacEnabled,
            autoProxyURL: pacUrl,
            bypassDomains: bypass
        )
    }

    private static func parseEndpoint(_ output: String) -> ProxyEndpointSnapshot {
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

    @discardableResult
    private static func runNetworkSetup(_ args: [String]) -> String {
        runCommand("/usr/sbin/networksetup", args)
    }

    private static func runCommand(_ exe: String, _ args: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }
}
