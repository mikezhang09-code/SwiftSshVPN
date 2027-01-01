import Foundation

/// One SSH host a profile's connection goes through, like OpenSSH's `ProxyJump`. The jump host
/// only opens a TCP channel to the VPS; the login and the host-key check stay between this Mac
/// and the VPS.
struct JumpEndpoint: Equatable, Sendable {
    var host: String
    var port: Int
    /// Nil leaves the user to `~/.ssh/config` and ssh's default.
    var user: String?
    /// Nil leaves the key to `~/.ssh/config`, the agent and ssh's defaults.
    var keyPath: String?
}

/// How the tunnel, the terminal and SFTP reach a profile's VPS when it has a jump host. The one
/// place that turns a profile's jump settings into ssh arguments, so every path gets the same
/// policy (docs/jump-host-from-gosshvpn.md).
enum JumpHost {
    static let sshPath = "/usr/bin/ssh"
    static let defaultPort = 22

    // MARK: - Profile settings

    /// The profile's own jump host fields, with defaults filled in: port 22, the VPS's user, and
    /// the VPS's key. Nil when the fields are empty.
    static func structured(_ profile: VPNProfile) -> JumpEndpoint? {
        let host = profile.jumpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return nil }
        let user = profile.jumpUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = profile.jumpKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let vpsUser = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let vpsKey = profile.authMode == .sshKey
            ? profile.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let keyPath = key.isEmpty ? vpsKey : key
        return JumpEndpoint(
            host: stripBrackets(host),
            port: profile.jumpPort > 0 ? profile.jumpPort : defaultPort,
            user: user.isEmpty ? (vpsUser.isEmpty ? nil : vpsUser) : user,
            keyPath: keyPath.isEmpty ? nil : SshConfigParser.expandPath(keyPath)
        )
    }

    /// The free-text `-J` value, kept for chains and for hosts set up in `~/.ssh/config`.
    static func freeText(_ profile: VPNProfile) -> String? {
        let text = profile.proxyJump.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Whether the connection goes through a jump host at all.
    static func hasJump(_ profile: VPNProfile) -> Bool {
        structured(profile) != nil || freeText(profile) != nil
    }

    /// The host and port this Mac actually connects to: the jump host when there is one,
    /// otherwise the VPS. Full VPN keeps this address outside the tunnel, and the kill switch
    /// lets ssh reach it.
    static func firstHop(of profile: VPNProfile) -> (host: String, port: Int) {
        if let jump = structured(profile) { return (jump.host, jump.port) }
        if let text = freeText(profile),
           let first = text.split(separator: ",").first.map({ String($0).trimmingCharacters(in: .whitespaces) }),
           let hop = parseHop(first) {
            return (hop.host, hop.port)
        }
        return (profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines), profile.port)
    }

    /// The names of the jump hosts in the profile, which the password helper must never answer.
    static func hostNames(_ profile: VPNProfile) -> [String] {
        var names: [String] = []
        if let jump = structured(profile) { names.append(jump.host) }
        if let text = freeText(profile) {
            for part in text.split(separator: ",") {
                if let hop = parseHop(String(part).trimmingCharacters(in: .whitespaces)) { names.append(hop.host) }
            }
        }
        return names
    }

    /// Parses one hop of a `-J` value: `[user@]host[:port]`, with an IPv6 address as `[addr]`
    /// or `[addr]:port`. Also accepts `ssh://[user@]host[:port]`.
    static func parseHop(_ text: String) -> JumpEndpoint? {
        var rest = text.trimmingCharacters(in: .whitespaces)
        if rest.lowercased().hasPrefix("ssh://") { rest = String(rest.dropFirst(6)) }
        guard !rest.isEmpty else { return nil }
        var user: String?
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[..<at])
            rest = String(rest[rest.index(after: at)...])
        }
        var host = rest
        var port = defaultPort
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return nil }
            host = String(rest[rest.index(after: rest.startIndex)..<close])
            let after = rest[rest.index(after: close)...]
            if after.hasPrefix(":") {
                guard let value = Int(after.dropFirst()), (1...65535).contains(value) else { return nil }
                port = value
            } else if !after.isEmpty {
                return nil
            }
        } else if rest.filter({ $0 == ":" }).count == 1, let colon = rest.firstIndex(of: ":") {
            host = String(rest[..<colon])
            guard let value = Int(rest[rest.index(after: colon)...]), (1...65535).contains(value) else { return nil }
            port = value
        }
        guard !host.isEmpty else { return nil }
        return JumpEndpoint(host: host, port: port, user: (user?.isEmpty ?? true) ? nil : user, keyPath: nil)
    }

    /// Why the profile's jump settings cannot be used, or nil when they can (or there are none).
    static func validationError(_ profile: VPNProfile) -> String? {
        let host = profile.jumpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = profile.proxyJump.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty && !text.isEmpty {
            return "Set either the jump host fields or the ProxyJump text, not both."
        }
        if !text.isEmpty {
            if text.hasPrefix("-") { return "The ProxyJump text cannot start with \"-\"." }
            if text.contains(where: { $0.isWhitespace }) { return "The ProxyJump text cannot contain spaces." }
            for part in text.split(separator: ",", omittingEmptySubsequences: false) {
                guard parseHop(String(part)) != nil else { return "The ProxyJump text \"\(part)\" is not [user@]host[:port]." }
            }
            return nil
        }
        guard !host.isEmpty else {
            let others = [profile.jumpUser, profile.jumpKeyPath].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            return others.contains(where: { !$0.isEmpty }) || profile.jumpPort != 0
                ? "Enter the jump host, or clear its other fields." : nil
        }
        if let problem = badName(stripBrackets(host), what: "jump host") { return problem }
        let user = profile.jumpUser.trimmingCharacters(in: .whitespacesAndNewlines)
        if !user.isEmpty, let problem = badName(user, what: "jump user") { return problem }
        if profile.jumpPort != 0 && !(1...65535).contains(profile.jumpPort) {
            return "The jump port must be between 1 and 65535."
        }
        let jumpPort = profile.jumpPort > 0 ? profile.jumpPort : defaultPort
        let vps = profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        if stripBrackets(host).lowercased() == stripBrackets(vps).lowercased() && jumpPort == profile.port {
            return "The jump host cannot be the VPS itself."
        }
        return nil
    }

    private static func badName(_ value: String, what: String) -> String? {
        if value.hasPrefix("-") { return "The \(what) cannot start with \"-\"." }
        if value.contains(where: { $0.isWhitespace || $0 == "@" || $0 == "'" || $0 == "\"" || $0 == "%" }) {
            return "The \(what) cannot contain spaces, quotes, % or @."
        }
        return nil
    }

    private static func stripBrackets(_ host: String) -> String {
        host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    }

    // MARK: - ssh arguments

    /// What the outer ssh needs to reach the VPS through the profile's jump host: a
    /// `ProxyCommand` for the jump host fields, `-J` for the free text, nothing without a jump
    /// host.
    static func sshArguments(
        for profile: VPNProfile,
        hop: HopSettings,
        knownHostsFiles: [String],
        keepalive: SshKeepaliveSettings
    ) -> [String] {
        if let jump = structured(profile) {
            return ["-o", "ProxyCommand=" + proxyCommand(jump: jump, hop: hop, knownHostsFiles: knownHostsFiles, keepalive: keepalive)]
        }
        if let text = freeText(profile) { return ["-J", text] }
        return []
    }

    /// How the jump host's own connection is checked and logged in.
    struct HopSettings: Equatable, Sendable {
        /// The check for the jump host's key.
        var hostKeyChecking: HostKeyChecking = .strict
        /// Connect to this address instead of looking up the jump host's name; used while a held
        /// tunnel keeps names from being looked up.
        var dialAddress: String?
        /// The jump host may use the password helper. Only when it logs in with the VPS's own
        /// key, so the helper can only be asked for that key's passphrase.
        var mayUseAskpass = false
        /// The profile's `IdentityAgent`, if any.
        var identityAgent = ""
    }

    /// The jump host's ssh command, hardened like the outer connection. OpenSSH's `-J` starts
    /// its hop without any of the outer command line's `-o` options or `-i`; this command gives
    /// the hop the app's known_hosts files, host-key check, key and batch mode. `~/.ssh/config`
    /// still applies, as for the outer connection.
    static func proxyCommand(
        jump: JumpEndpoint,
        hop: HopSettings,
        knownHostsFiles: [String],
        keepalive: SshKeepaliveSettings
    ) -> String {
        var parts: [String] = []
        if !hop.mayUseAskpass {
            // The outer ssh's password helper answers with the VPS's secret; the hop must not
            // send it to the jump host.
            parts += ["/usr/bin/env", "-u", "SSH_ASKPASS", "-u", "SSH_ASKPASS_REQUIRE", "-u", "SWIFTSSHVPN_ASKPASS_FILE"]
        }
        parts += [sshPath, "-T", "-a", "-x"]
        var options = [
            "ClearAllForwardings=yes", "ControlMaster=no", "ControlPath=none", "PermitLocalCommand=no",
            "ConnectTimeout=8",
            "ServerAliveInterval=\(keepalive.intervalSeconds)", "ServerAliveCountMax=\(keepalive.countMax)",
            "StrictHostKeyChecking=\(hop.hostKeyChecking.rawValue)",
            "PasswordAuthentication=no", "KbdInteractiveAuthentication=no",
        ]
        let files = knownHostsFiles.filter { !$0.isEmpty }
        if !files.isEmpty {
            options.append("UserKnownHostsFile=" + files.map { "\"\($0)\"" }.joined(separator: " "))
        }
        let isFidoKey = jump.keyPath.map { SshKeyDiscovery.isSecurityKeyFile(path: $0) } ?? false
        if !hop.mayUseAskpass && !isFidoKey { options.append("BatchMode=yes") }
        let agent = SshConfigParser.expandPath(hop.identityAgent.trimmingCharacters(in: .whitespacesAndNewlines))
        if !agent.isEmpty { options.append("IdentityAgent=\(agent)") }
        if let keyPath = jump.keyPath, !keyPath.isEmpty { options.append("IdentitiesOnly=yes") }
        if let address = hop.dialAddress, address.lowercased() != jump.host.lowercased() {
            let host = jump.host.lowercased()
            options.append("HostName=\(address)")
            options.append("HostKeyAlias=\(jump.port == 22 ? host : "[\(host)]:\(jump.port)")")
        }
        for option in options { parts += ["-o", option] }
        if let keyPath = jump.keyPath, !keyPath.isEmpty { parts += ["-i", keyPath] }
        parts += ["-p", "\(jump.port)"]
        if let user = jump.user { parts += ["-l", user] }
        var quoted = parts.map { shellQuote($0).replacingOccurrences(of: "%", with: "%%") }
        // OpenSSH fills in the VPS's name and port; the brackets keep an IPv6 address whole.
        quoted += ["-W", "'[%h]:%p'", "--", shellQuote(jump.host).replacingOccurrences(of: "%", with: "%%")]
        return quoted.joined(separator: " ")
    }

    /// POSIX single quotes: OpenSSH runs a `ProxyCommand` with the user's shell and `-c`.
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
