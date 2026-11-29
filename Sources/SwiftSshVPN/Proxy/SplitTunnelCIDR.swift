import Foundation
import Darwin

/// Validates IPv4/IPv6 CIDR specifications strictly via `inet_pton` and builds split-tunnel route lists.
enum SplitTunnelCIDR {
    static let lanBypassCIDRs: [String] = [
        "10.0.0.0/8",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "169.254.0.0/16"
    ]

    /// Validates an IPv4 or IPv6 CIDR (or bare IP, normalized to `/32` or `/128`).
    /// Returns nil for malformed or unsafe strings so nothing unvalidated reaches `route`.
    static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "." || $0 == ":" || $0 == "/") }) else {
            return nil
        }

        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let ipPart = String(parts[0])

        var v4 = in_addr()
        if inet_pton(AF_INET, ipPart, &v4) == 1 {
            let prefix: Int
            if parts.count == 2 {
                guard let p = Int(parts[1]), (0...32).contains(p) else { return nil }
                prefix = p
            } else {
                prefix = 32
            }
            let hostMask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << UInt32(32 - prefix))
            let net = UInt32(bigEndian: v4.s_addr) & hostMask
            var netAddr = in_addr(s_addr: net.bigEndian)
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &netAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            return "\(String(cString: buf))/\(prefix)"
        }

        var v6 = in6_addr()
        if inet_pton(AF_INET6, ipPart, &v6) == 1 {
            let prefix: Int
            if parts.count == 2 {
                guard let p = Int(parts[1]), (0...128).contains(p) else { return nil }
                prefix = p
            } else {
                prefix = 128
            }
            return "\(ipPart)/\(prefix)"
        }

        return nil
    }

    static func parseList(_ text: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for token in text.components(separatedBy: CharacterSet(charactersIn: ",;\n\r\t ")) {
            if let norm = normalize(token), seen.insert(norm).inserted {
                result.append(norm)
            }
        }
        return result
    }

    static func normalizeIPv4(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var v4 = in_addr()
        guard !trimmed.isEmpty, inet_pton(AF_INET, trimmed, &v4) == 1 else { return nil }
        return trimmed
    }

    static func parseIPv4List(_ text: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for token in text.components(separatedBy: CharacterSet(charactersIn: ",;\n\r\t ")) {
            if let ip = normalizeIPv4(token), seen.insert(ip).inserted {
                result.append(ip)
            }
        }
        return result
    }

    static func normalizeIP(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "." || $0 == ":") }) else {
            return nil
        }
        var v4 = in_addr()
        if inet_pton(AF_INET, trimmed, &v4) == 1 {
            return trimmed
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, trimmed, &v6) == 1 {
            return trimmed
        }
        return nil
    }

    static func parseIPList(_ text: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for token in text.components(separatedBy: CharacterSet(charactersIn: ",;\n\r\t ")) {
            if let ip = normalizeIP(token), seen.insert(ip).inserted {
                result.append(ip)
            }
        }
        return result
    }

    static func loadBundledChinaIPv4CIDRs() -> [String] {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "china_ipv4", withExtension: "txt"),
            Bundle.module.url(forResource: "china_ipv4", withExtension: "txt")
        ]
        for url in candidates.compactMap({ $0 }) {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                return text
                    .split(separator: "\n")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            }
        }
        return []
    }

    static func effectiveBypassCIDRs(
        bypassLAN: Bool,
        bypassChinaIPs: Bool,
        customBypassCIDRs: [String]
    ) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        func appendValid(_ list: [String]) {
            for item in list {
                if let norm = normalize(item), seen.insert(norm).inserted {
                    out.append(norm)
                }
            }
        }
        if bypassLAN {
            appendValid(lanBypassCIDRs)
        }
        if bypassChinaIPs {
            appendValid(loadBundledChinaIPv4CIDRs())
        }
        appendValid(customBypassCIDRs)
        return out
    }
}
