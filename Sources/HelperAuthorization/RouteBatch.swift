import Foundation
import Darwin

/// One IPv4 or IPv6 destination prefix for a bulk route operation.
public struct RouteCIDR: Equatable, Sendable {
    public enum Family: Equatable, Sendable {
        case inet
        case inet6

        var addressLength: Int { self == .inet ? 4 : 16 }
        var maxPrefix: Int { self == .inet ? 32 : 128 }
    }

    public let family: Family
    /// Network address with host bits cleared.
    public let address: [UInt8]
    public let prefixLength: Int

    /// Parses `a.b.c.d/n`, `x::/n`, or a bare address (a host prefix).
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2,
              let parsed = RouteAddress.parse(String(parts[0])) else { return nil }
        let family = parsed.family
        let bytes = parsed.bytes
        let prefix: Int
        if parts.count == 2 {
            guard let p = Int(parts[1]), (0...family.maxPrefix).contains(p) else { return nil }
            prefix = p
        } else {
            prefix = family.maxPrefix
        }
        self.family = family
        self.prefixLength = prefix
        self.address = RouteMessage.applyMask(bytes, prefixLength: prefix)
    }

    /// Parses one prefix per line, skipping blank lines, `#` comments, and invalid entries.
    public static func parseList(_ text: String) -> [RouteCIDR] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let entry = line.trimmingCharacters(in: .whitespaces)
            guard !entry.isEmpty, !entry.hasPrefix("#") else { return nil }
            return RouteCIDR(entry)
        }
    }
}

public enum RouteAddress {
    /// Parses a literal IPv4 or IPv6 address into its family and network-order bytes.
    public static func parse(_ text: String) -> (family: RouteCIDR.Family, bytes: [UInt8])? {
        // macOS `inet_pton` accepts `fe80::1%en0` and embeds the interface index in the
        // address bytes. Scoped (link-local) addresses are rejected here so those routes
        // keep using `/sbin/route`, which handles scope explicitly.
        guard !text.contains("%") else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            return (.inet, withUnsafeBytes(of: &v4) { Array($0) })
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 {
            return (.inet6, withUnsafeBytes(of: &v6) { Array($0) })
        }
        return nil
    }
}

/// Builds `PF_ROUTE` messages so thousands of routes can be installed from one process
/// instead of one `/sbin/route` launch per prefix.
public enum RouteMessage {
    public enum Operation: Sendable {
        case add
        case delete
    }

    /// Size of `struct rt_msghdr`, the fixed header every routing message starts with.
    public static var headerSize: Int { MemoryLayout<rt_msghdr>.size }

    /// Encodes one add or delete for `destination`. `gateway` must be the same family as
    /// `destination` and is required for `.add`; a delete matches on destination and netmask.
    public static func build(
        _ operation: Operation,
        destination: RouteCIDR,
        gateway: [UInt8]?,
        sequence: Int32
    ) -> [UInt8]? {
        if let gateway, gateway.count != destination.family.addressLength { return nil }
        if operation == .add, gateway == nil { return nil }

        var body = encodeSockaddr(family: destination.family, bytes: destination.address)
        var addrs = RTA_DST
        var flags = RTF_UP | RTF_STATIC
        if let gateway {
            body += encodeSockaddr(family: destination.family, bytes: gateway)
            addrs |= RTA_GATEWAY
            flags |= RTF_GATEWAY
        }
        body += encodeSockaddr(
            family: destination.family,
            bytes: netmaskBytes(family: destination.family, prefixLength: destination.prefixLength)
        )
        addrs |= RTA_NETMASK

        var header = rt_msghdr()
        header.rtm_msglen = UInt16(headerSize + body.count)
        header.rtm_version = UInt8(RTM_VERSION)
        header.rtm_type = UInt8(operation == .add ? RTM_ADD : RTM_DELETE)
        header.rtm_flags = flags
        header.rtm_addrs = addrs
        header.rtm_seq = sequence
        let headerBytes = withUnsafeBytes(of: &header) { Array($0) }
        return headerBytes + body
    }

    /// A `sockaddr_in` / `sockaddr_in6` carrying `bytes`, padded to the routing socket's
    /// 4-byte alignment (both sizes are already multiples of 4).
    static func encodeSockaddr(family: RouteCIDR.Family, bytes: [UInt8]) -> [UInt8] {
        switch family {
        case .inet:
            var sa = sockaddr_in()
            sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sa.sin_family = sa_family_t(AF_INET)
            withUnsafeMutableBytes(of: &sa.sin_addr) { $0.copyBytes(from: bytes.prefix(4)) }
            return withUnsafeBytes(of: &sa) { Array($0) }
        case .inet6:
            var sa = sockaddr_in6()
            sa.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sa.sin6_family = sa_family_t(AF_INET6)
            withUnsafeMutableBytes(of: &sa.sin6_addr) { $0.copyBytes(from: bytes.prefix(16)) }
            return withUnsafeBytes(of: &sa) { Array($0) }
        }
    }

    static func netmaskBytes(family: RouteCIDR.Family, prefixLength: Int) -> [UInt8] {
        applyMask([UInt8](repeating: 0xff, count: family.addressLength), prefixLength: prefixLength)
    }

    /// Clears every bit past `prefixLength`.
    static func applyMask(_ bytes: [UInt8], prefixLength: Int) -> [UInt8] {
        var out = bytes
        for i in out.indices {
            let bitsInByte = max(0, min(8, prefixLength - i * 8))
            let mask: UInt8 = bitsInByte == 0 ? 0 : UInt8(truncatingIfNeeded: 0xff << (8 - bitsInByte))
            out[i] &= mask
        }
        return out
    }
}
