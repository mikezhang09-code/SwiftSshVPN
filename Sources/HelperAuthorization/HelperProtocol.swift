import Foundation

/// Shared control protocol contract and policy models between `SwiftSshVPN`,
/// `SwiftSshVPNHelper`, and the unit test suite.
public enum HelperProtocol {
    public static let version = "11"

    /// Validates that a decoded request carries the expected protocol version.
    /// Read-only `info` requests bypass version checking so an older or mismatched app
    /// can detect that it needs to reinstall/update the daemon.
    public static func validateVersion(_ version: String?, cmd: String) -> String? {
        guard cmd != "info" else { return nil }
        guard version == Self.version else {
            return "Unsupported helper protocol version '\(version ?? "missing")' (expected '\(Self.version)')"
        }
        return nil
    }
}

/// Experimental / tunable parameters passed to `hev-socks5-tunnel`.
/// Defaults preserve the validated baseline until benchmark evidence justifies changes.
public struct HevTunnelConfig: Codable, Equatable, Hashable, Sendable {
    public static let `default` = HevTunnelConfig()

    /// hev closes a session after this long with no data in either direction, which drops idle
    /// interactive `ssh` sessions and websockets. hev uses the same timer for UDP sessions, whose
    /// table is small; that kept the default at 10 minutes until the app began ending UDP
    /// sessions itself, within seconds (`Socks5Server.defaultUdpAssociationLifetime`).
    public static let defaultReadWriteTimeoutMs = 3_600_000
    /// Earlier defaults, which every profile saved by those builds carries. They move to the
    /// current default on load, once: a config saved with `timeoutDefaultsVersion` keeps whatever
    /// the user chose, 10 minutes included.
    static let earlierDefaultReadWriteTimeoutsMs: Set<Int> = [120_000, 600_000]
    static let timeoutDefaultsVersion = 2
    public static let readWriteTimeoutRangeMs = 5_000...3_600_000

    public var mtu: Int
    /// Not shown in the app: hev ignores it on macOS (`hev_tunnel_open` in
    /// `hev-tunnel-macos.c` never uses it). Kept so saved profiles and the helper keep working.
    public var multiQueue: Bool
    public var taskStackSize: Int
    public var tcpBufferSize: Int
    public var connectTimeoutMs: Int
    public var readWriteTimeoutMs: Int

    public init(
        mtu: Int = 8500,
        multiQueue: Bool = false,
        taskStackSize: Int = 606_208,
        tcpBufferSize: Int = 524_288,
        connectTimeoutMs: Int = 15_000,
        readWriteTimeoutMs: Int = HevTunnelConfig.defaultReadWriteTimeoutMs
    ) {
        self.mtu = max(576, min(9000, mtu))
        self.multiQueue = multiQueue
        self.taskStackSize = max(65_536, min(2_097_152, taskStackSize))
        self.tcpBufferSize = max(65_536, min(4_194_304, tcpBufferSize))
        self.connectTimeoutMs = max(1_000, min(60_000, connectTimeoutMs))
        self.readWriteTimeoutMs = max(
            Self.readWriteTimeoutRangeMs.lowerBound,
            min(Self.readWriteTimeoutRangeMs.upperBound, readWriteTimeoutMs)
        )
    }

    enum CodingKeys: String, CodingKey {
        case mtu
        case multiQueue
        case taskStackSize
        case tcpBufferSize
        case connectTimeoutMs
        case readWriteTimeoutMs
        case timeoutDefaultsVersion
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(mtu, forKey: .mtu)
        try c.encode(multiQueue, forKey: .multiQueue)
        try c.encode(taskStackSize, forKey: .taskStackSize)
        try c.encode(tcpBufferSize, forKey: .tcpBufferSize)
        try c.encode(connectTimeoutMs, forKey: .connectTimeoutMs)
        try c.encode(readWriteTimeoutMs, forKey: .readWriteTimeoutMs)
        try c.encode(Self.timeoutDefaultsVersion, forKey: .timeoutDefaultsVersion)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var readWriteTimeoutMs = try c.decodeIfPresent(Int.self, forKey: .readWriteTimeoutMs)
            ?? Self.defaultReadWriteTimeoutMs
        let savedVersion = try c.decodeIfPresent(Int.self, forKey: .timeoutDefaultsVersion) ?? 1
        if savedVersion < Self.timeoutDefaultsVersion, Self.earlierDefaultReadWriteTimeoutsMs.contains(readWriteTimeoutMs) {
            readWriteTimeoutMs = Self.defaultReadWriteTimeoutMs
        }
        self.init(
            mtu: try c.decodeIfPresent(Int.self, forKey: .mtu) ?? 8500,
            multiQueue: try c.decodeIfPresent(Bool.self, forKey: .multiQueue) ?? false,
            taskStackSize: try c.decodeIfPresent(Int.self, forKey: .taskStackSize) ?? 606_208,
            tcpBufferSize: try c.decodeIfPresent(Int.self, forKey: .tcpBufferSize) ?? 524_288,
            connectTimeoutMs: try c.decodeIfPresent(Int.self, forKey: .connectTimeoutMs) ?? 15_000,
            readWriteTimeoutMs: readWriteTimeoutMs
        )
    }
}

public struct HelperControlRequest: Codable, Equatable, Sendable {
    public var version: String?
    public var cmd: String
    public var runId: String?
    public var socksPort: Int?
    public var vpsIP: String?
    public var sshPort: Int?
    public var ipv6TcpEnabled: Bool?
    public var bypassCidrs: [String]?
    public var proxyCidrs: [String]?
    public var dnsServers: [String]?
    public var offset: UInt64?
    public var hevConfig: HevTunnelConfig?
    public var enableSystemKillSwitch: Bool?
    public var block: Bool?
    public var preserveKillSwitch: Bool?

    public init(
        version: String? = HelperProtocol.version,
        cmd: String,
        runId: String? = nil,
        socksPort: Int? = nil,
        vpsIP: String? = nil,
        sshPort: Int? = nil,
        ipv6TcpEnabled: Bool? = nil,
        bypassCidrs: [String]? = nil,
        proxyCidrs: [String]? = nil,
        dnsServers: [String]? = nil,
        offset: UInt64? = nil,
        hevConfig: HevTunnelConfig? = nil,
        enableSystemKillSwitch: Bool? = nil,
        block: Bool? = nil,
        preserveKillSwitch: Bool? = nil
    ) {
        self.version = version
        self.cmd = cmd
        self.runId = runId
        self.socksPort = socksPort
        self.vpsIP = vpsIP
        self.sshPort = sshPort
        self.ipv6TcpEnabled = ipv6TcpEnabled
        self.bypassCidrs = bypassCidrs
        self.proxyCidrs = proxyCidrs
        self.dnsServers = dnsServers
        self.offset = offset
        self.hevConfig = hevConfig
        self.enableSystemKillSwitch = enableSystemKillSwitch
        self.block = block
        self.preserveKillSwitch = preserveKillSwitch
    }
}

public struct HelperControlResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: String?
    public var version: String?
    public var hevSha256: String?
    public var helperShSha256: String?
    public var runDir: String?
    public var runId: String?
    public var status: String?
    public var logDelta: String?
    public var nextOffset: UInt64?
    public var authorized: Bool?

    public init(
        ok: Bool,
        error: String? = nil,
        version: String? = nil,
        hevSha256: String? = nil,
        helperShSha256: String? = nil,
        runDir: String? = nil,
        runId: String? = nil,
        status: String? = nil,
        logDelta: String? = nil,
        nextOffset: UInt64? = nil,
        authorized: Bool? = nil
    ) {
        self.ok = ok
        self.error = error
        self.version = version
        self.hevSha256 = hevSha256
        self.helperShSha256 = helperShSha256
        self.runDir = runDir
        self.runId = runId
        self.status = status
        self.logDelta = logDelta
        self.nextOffset = nextOffset
        self.authorized = authorized
    }
}

public enum HelperStopOutcome: Equatable, Sendable {
    case stopped
    case alreadyStopped
    case stopTimedOut(String)
    /// A different run is active; this stop was stale and changed nothing.
    case superseded
    /// The client holds no run ID, so it owns nothing and sent no request.
    case noActiveOwner
}

/// Response `status` values the helper uses for ownership outcomes.
public enum HelperStatus {
    /// The request named a run that is no longer the owner; nothing was changed.
    public static let superseded = "superseded"
}

/// Decides which run may stop the tunnel or change PF protection, so a late request from a
/// superseded run (or from a client that never owned a run) cannot tear down a successor.
///
/// Two owners are tracked:
/// - `activeRunId`: the run whose `vpn-helper.sh` process is (or was last) active.
/// - `pfOwnerRunId`: the run that owns the kill-switch anchor and PF token. It outlives its
///   process when a stop preserves protection, so that run can still release it later, and
///   it moves to the next run when that run starts.
///
/// Every client mutation must name a nonempty run ID. Unscoped stops exist only inside the
/// helper (daemon shutdown and a new `start` superseding the old run).
public enum HelperRunOwnership {
    public static func pollMatches(requestedRunId: String?, activeRunId: String?) -> Bool {
        guard let activeRunId else { return false }
        guard let requestedRunId, !requestedRunId.isEmpty else { return true }
        return requestedRunId == activeRunId
    }

    /// True when a `refresh_routes` or `move_vps` request naming `requestedRunId` may touch the active run.
    /// Unlike `poll`, the run must be named: a refresh from a stale client must not disturb
    /// a successor run.
    public static func routeRefreshAllowed(requestedRunId: String?, activeRunId: String?) -> Bool {
        guard let requestedRunId, !requestedRunId.isEmpty, let activeRunId else { return false }
        return requestedRunId == activeRunId
    }

    /// Reads the script's answer to a `move_vps` request: nil until it names `vpsIP`, then
    /// whether the route to that VPS was added.
    public static func vpsMoveResult(_ text: String?, vpsIP: String) -> Bool? {
        let parts = (text ?? "").split(whereSeparator: \.isWhitespace)
        guard parts.count == 2, parts[0] == vpsIP else { return nil }
        return parts[1] == "ok"
    }

    /// True when a client `stop` naming `requestedRunId` may stop the active process.
    public static func stopShouldProceed(requestedRunId: String?, activeRunId: String?) -> Bool {
        guard let requestedRunId, !requestedRunId.isEmpty, let activeRunId else { return false }
        return requestedRunId == activeRunId
    }

    /// True when `requestedRunId` currently owns PF protection: it is the active run, or no
    /// run is active and it is the run that last held protection.
    public static func ownsProtection(
        requestedRunId: String?,
        activeRunId: String?,
        pfOwnerRunId: String?
    ) -> Bool {
        guard let requestedRunId, !requestedRunId.isEmpty else { return false }
        if let activeRunId {
            return requestedRunId == activeRunId
        }
        return requestedRunId == pfOwnerRunId
    }

    /// Whether a client `stop` should also release PF protection.
    public static func shouldDisableKillSwitchOnStop(
        requestedRunId: String?,
        activeRunId: String?,
        pfOwnerRunId: String?,
        preserveKillSwitch: Bool
    ) -> Bool {
        guard !preserveKillSwitch else { return false }
        return ownsProtection(requestedRunId: requestedRunId, activeRunId: activeRunId, pfOwnerRunId: pfOwnerRunId)
    }

    /// Whether a daemon that launchd is stopping (`kickstart -k`, an upgrade, shutdown) should
    /// leave PF protection loaded for the next daemon instead of releasing it. While the app
    /// that owns protection is alive, the next daemon keeps it (`HelperStartupRecovery`), so
    /// the app's repair never runs unprotected. Releasing it here opened a gap of several
    /// seconds in which traffic left outside the tunnel.
    public static func keepKillSwitchOnShutdown(
        pfActive: Bool,
        pfOwnerRunId: String?,
        ownerAppAlive: Bool
    ) -> Bool {
        guard let pfOwnerRunId, !pfOwnerRunId.isEmpty else { return false }
        return pfActive && ownerAppAlive
    }

    /// Whether a client `killswitch` request may change PF. Blocking requires the active run;
    /// unblocking is also allowed for the run that still owns preserved protection.
    public static func killSwitchChangeAllowed(
        block: Bool,
        requestedRunId: String?,
        activeRunId: String?,
        pfOwnerRunId: String?
    ) -> Bool {
        if block {
            guard let requestedRunId, !requestedRunId.isEmpty, let activeRunId else { return false }
            return requestedRunId == activeRunId
        }
        return ownsProtection(requestedRunId: requestedRunId, activeRunId: activeRunId, pfOwnerRunId: pfOwnerRunId)
    }
}

/// Root-owned record of what the helper owns, written whenever the active run or PF state
/// changes, so a restarted daemon can tell a live run from a dead one before touching PF.
public struct HelperRunJournal: Codable, Equatable, Sendable {
    public var runId: String?
    public var runDir: String?
    /// PID of the `vpn-helper.sh` process for `runId`.
    public var pid: Int32?
    /// PID of the app that started `runId`.
    public var appPid: Int32?
    public var pfOwnerRunId: String?
    public var pfActive: Bool
    public var vpsIP: String?
    public var sshPort: Int?

    public init(
        runId: String? = nil,
        runDir: String? = nil,
        pid: Int32? = nil,
        appPid: Int32? = nil,
        pfOwnerRunId: String? = nil,
        pfActive: Bool = false,
        vpsIP: String? = nil,
        sshPort: Int? = nil
    ) {
        self.runId = runId
        self.runDir = runDir
        self.pid = pid
        self.appPid = appPid
        self.pfOwnerRunId = pfOwnerRunId
        self.pfActive = pfActive
        self.vpsIP = vpsIP
        self.sshPort = sshPort
    }

    /// Nothing is owned, so the journal file should not exist.
    public var isEmpty: Bool { runId == nil && pfOwnerRunId == nil && !pfActive }
}

/// What a freshly started daemon does with state left by its predecessor.
public enum HelperStartupRecovery {
    public enum JournalState: Equatable {
        case missing
        case malformed
        case valid(HelperRunJournal)
    }

    public enum Action: Equatable {
        /// The previous run is still alive: take it over and keep its PF protection.
        case adopt
        /// The run is gone but its app is alive and protection was on: keep the anchor and
        /// token, owned by the dead run, so the app can hand over or release it.
        case keepProtection
        /// Nothing alive owns protection: release the app-owned anchor and token.
        case cleanup
        /// The journal cannot be read but our anchor has rules: keep them until the next
        /// `start` takes ownership, rather than dropping protection blind.
        case failClosed
    }

    public static func decide(
        journal: JournalState,
        runAlive: Bool,
        appAlive: Bool,
        anchorHasRules: Bool
    ) -> Action {
        switch journal {
        case .missing:
            return .cleanup
        case .malformed:
            return anchorHasRules ? .failClosed : .cleanup
        case .valid(let record):
            if record.runId != nil, runAlive {
                return .adopt
            }
            if record.pfActive, appAlive {
                return .keepProtection
            }
            return .cleanup
        }
    }
}

/// Pure generator for macOS `pf` anchor rules implementing the helper-managed system kill switch.
public enum PfKillSwitchPolicy {
    /// Nested under macOS `/etc/pf.conf`'s built-in `anchor "com.apple/*"` so rules enforce
    /// atomically via `pfctl -a` + `pfctl -E`/`-X` without modifying `/etc/pf.conf`.
    public static let anchorName = "com.apple/swiftsshvpn.killswitch"

    /// Result of trying to enable PF for the kill switch.
    public enum EnableOutcome: Equatable {
        /// PF is enabled. `token` is the reference from `pfctl -E`, to be released with
        /// `pfctl -X`; it is nil when PF was confirmed enabled but no token could be parsed.
        case enabled(token: String?)
        /// PF could not be confirmed enabled; the kill switch must not be reported active.
        /// `strayToken` is a token `pfctl -E` printed anyway, which the caller must release.
        case failed(reason: String, strayToken: String?)
    }

    /// Decides whether `pfctl -E` really enabled PF.
    ///
    /// A loaded anchor does nothing while PF is disabled, so reporting the kill switch active
    /// without this check can leave traffic unprotected while the app believes it is blocked.
    ///
    /// - Parameters:
    ///   - exitCode: exit status of `pfctl -E`.
    ///   - output: its combined stdout and stderr (the token is printed on stderr).
    ///   - statusInfo: returns `pfctl -s info` output, or nil if that command failed. Called
    ///     only when no token can be parsed.
    public static func evaluateEnable(
        exitCode: Int32,
        output: String,
        statusInfo: () -> String?
    ) -> EnableOutcome {
        let token = extractEnableToken(from: output)
        guard exitCode == 0 else {
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(
                reason: "pfctl -E failed (exit \(exitCode))\(detail.isEmpty ? "" : ": \(detail)")",
                strayToken: token
            )
        }
        if let token {
            return .enabled(token: token)
        }
        guard let info = statusInfo(), statusIsEnabled(info: info) else {
            return .failed(
                reason: "pfctl -E returned no token and `pfctl -s info` does not report PF as Enabled",
                strayToken: nil
            )
        }
        return .enabled(token: nil)
    }

    /// Parses the `Token : <number>` line that `pfctl -E` prints.
    public static func extractEnableToken(from output: String) -> String? {
        for line in output.components(separatedBy: .newlines) {
            let lower = line.lowercased()
            if lower.contains("token"), let colon = line.firstIndex(of: ":") {
                let candidate = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty, candidate.allSatisfy({ $0.isASCII && $0.isNumber }) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// True when `pfctl -s info` output reports `Status: Enabled`.
    public static func statusIsEnabled(info: String) -> Bool {
        for line in info.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("status:") else { continue }
            let value = trimmed.dropFirst("status:".count).trimmingCharacters(in: .whitespaces)
            return value.lowercased().hasPrefix("enabled")
        }
        return false
    }

    /// Extracts a concrete tunnel interface name (such as `utun10`) from a helper status string
    /// like `running:utun10`. Rejects non-concrete names or characters unsafe for PF rules.
    public static func utunInterface(fromStatus status: String) -> String? {
        let trimmed = status.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("running:") else { return nil }
        let iface = String(trimmed.dropFirst("running:".count))
        guard iface.hasPrefix("utun"), iface.count > 4 else { return nil }
        let suffix = iface.dropFirst(4)
        guard suffix.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return iface
    }

    /// Generates PF rules that allow loopback, DHCP, SSH transport to `vpsIP:sshPort`,
    /// configured bypass CIDRs, and `utun` tunnel traffic (when `utunInterface` is present),
    /// while dropping all other outbound IPv4/IPv6 packets when blocking is engaged.
    public static func renderAnchorRules(
        vpsIP: String,
        sshPort: Int = 22,
        utunInterface: String? = nil,
        bypassCidrs: [String] = []
    ) -> String? {
        let cleanVps = vpsIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidAddressOrCIDR(cleanVps), (1...65535).contains(sshPort) else {
            return nil
        }

        // `no state` is essential on every pass rule: macOS PF otherwise implies `flags S/SA keep state`,
        // which rejects packets on SSH, bypass, and utun sockets that were already established before PF loaded.
        var lines: [String] = [
            "# Managed by SwiftSshVPN privileged helper",
            "pass quick on lo0 all no state",
            "pass in quick proto udp from any port { 67, 68 } to any port { 67, 68 } no state",
            "pass out quick proto udp from any port { 67, 68 } to any port { 67, 68 } no state",
            "pass out quick proto tcp from any to \(cleanVps) port \(sshPort) no state"
        ]

        if let utun = utunInterface?.trimmingCharacters(in: .whitespacesAndNewlines),
           !utun.isEmpty,
           utun.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            lines.append("pass out quick on \(utun) all no state")
        }

        var validBypass: [String] = []
        validBypass.reserveCapacity(bypassCidrs.count)
        for raw in bypassCidrs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidAddressOrCIDR(trimmed) {
                validBypass.append(trimmed)
            }
        }

        // Using a single PF `const` table for large lists (e.g. ~5,500 China IPv4 CIDRs) keeps
        // payload size small and parses in ~15ms vs ~5s for 5,500 individual filter rules.
        if validBypass.count > 16 {
            let chunkSize = 128
            for start in stride(from: 0, to: validBypass.count, by: chunkSize) {
                let end = min(start + chunkSize, validBypass.count)
                let joined = validBypass[start..<end].joined(separator: ", ")
                lines.append("table <swiftsshvpn_bypass> const { \(joined) }")
            }
            lines.append("pass out quick from any to <swiftsshvpn_bypass> no state")
        } else {
            for cidr in validBypass {
                lines.append("pass out quick from any to \(cidr) no state")
            }
        }

        // Permit link-local IPv6 NDP/multicast on local links so Wi-Fi/Ethernet remain viable.
        lines.append("pass quick inet6 proto ipv6-icmp from fe80::/10 to ff02::/16 no state")
        lines.append("block drop out all")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func isValidAddressOrCIDR(_ value: String) -> Bool {
        guard !value.isEmpty,
              value.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "." || $0 == ":" || $0 == "/") }) else {
            return false
        }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return false }
        let ip = String(parts[0])
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            if parts.count == 2 {
                guard let p = Int(parts[1]), (0...32).contains(p) else { return false }
            }
            return true
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, ip, &v6) == 1 {
            if parts.count == 2 {
                guard let p = Int(parts[1]), (0...128).contains(p) else { return false }
            }
            return true
        }
        return false
    }
}
