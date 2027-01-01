import Foundation
import Security
import ServiceManagement
import HelperAuthorization

enum ProxyMode: String, Codable, CaseIterable, Identifiable {
    case fullVPN = "Full VPN (utun)"
    case systemProxy = "System Proxy (No Root)"
    case localOnly = "Local Proxy Only"

    var id: String { rawValue }
}

/// Curated configuration profiles so users do not have to guess 10+ low-level toggles.
enum VPNProfilePreset: String, CaseIterable, Identifiable {
    case recommended = "Recommended (Fast + Tailscale-Safe)"
    case chinaSplitTunnel = "China Split Tunnel"
    case strictKillSwitch = "Strict Kill Switch"
    case systemProxy = "System Proxy (No Root)"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .recommended: return "Recommended"
        case .chinaSplitTunnel: return "China Split"
        case .strictKillSwitch: return "Strict PF"
        case .systemProxy: return "System Proxy"
        }
    }

    var summary: String {
        switch self {
        case .recommended:
            return "Full VPN with fast HTTP/2 TCP (UDP relay OFF), instant IPv4 DNS, Proxy Kill Switch, LAN bypass, and Tailscale peer (100.x) compatibility."
        case .chinaSplitTunnel:
            return "Recommended Full VPN settings plus APNIC China IP bypass so domestic traffic goes direct while international traffic uses the tunnel."
        case .strictKillSwitch:
            return "Full VPN with PF firewall System Kill Switch enabled to prevent non-tunnel leaks during reconnects (blocks Tailscale 100.x peers while active)."
        case .systemProxy:
            return "Configures macOS HTTP/SOCKS proxy without admin prompts or utun routes; preserves full Tailscale access."
        }
    }
}

/// OpenSSH `ServerAliveInterval` / `ServerAliveCountMax` for the tunnel workers.
///
/// A worker is dropped after roughly `interval * countMax` seconds without a reply from the
/// server. Too tight a budget kills healthy workers whenever a saturated uplink delays the
/// keepalive reply; faster dead-path detection comes from the app's liveness probes instead.
struct SshKeepaliveSettings: Equatable, Hashable {
    static let intervalRange = 3...60
    static let countMaxRange = 1...10
    static let `default` = SshKeepaliveSettings(intervalSeconds: 10, countMax: 3)

    let intervalSeconds: Int
    let countMax: Int

    init(intervalSeconds: Int, countMax: Int) {
        self.intervalSeconds = Self.intervalRange.clamp(intervalSeconds)
        self.countMax = Self.countMaxRange.clamp(countMax)
    }

    /// Seconds of server silence before OpenSSH gives up on the connection.
    var deadlineSeconds: Int { intervalSeconds * countMax }

    var sshOptions: [String] {
        [
            "-o", "ServerAliveInterval=\(intervalSeconds)",
            "-o", "ServerAliveCountMax=\(countMax)"
        ]
    }
}

private extension ClosedRange where Bound == Int {
    func clamp(_ value: Int) -> Int { Swift.max(lowerBound, Swift.min(upperBound, value)) }
}

struct PortForwardRule: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var localPort: Int = 18080
    var remoteHost: String = "127.0.0.1"
    var remotePort: Int = 80
    var enabled: Bool = true
}

struct VPNProfile: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var name: String = "My VPS"
    var hostname: String = ""
    var port: Int = 22
    var username: String = "root"
    var authMode: AuthMode = .sshKey
    var privateKeyPath: String = ""
    var socksPort: Int = 1088
    var httpProxyPort: Int = 1089
    var proxyMode: ProxyMode = .fullVPN
    /// Off: the VPS is used only for the SSH terminal and file transfer. It is never connected
    /// as a VPN or proxy, by hand, at launch, from swiftsshvpnctl or by failover.
    var vpnAllowed: Bool = true
    var sshPoolSize: Int = 2
    var autoReconnect: Bool = true
    var killSwitch: Bool = false
    var systemKillSwitch: Bool = false
    var allowPacDirectFallback: Bool = false
    var blockIPv6Dns: Bool = false
    var reconnectMaxDelaySeconds: Int = 12
    var autoFailoverAfterAttempts: Int = 3
    var sshKeepaliveIntervalSeconds: Int = SshKeepaliveSettings.default.intervalSeconds
    var sshKeepaliveCountMax: Int = SshKeepaliveSettings.default.countMax
    var hevConfig: HevTunnelConfig = .default
    var bypassLAN: Bool = true
    var bypassChinaIPs: Bool = false
    var customBypassCIDRs: [String] = []
    var customProxyCIDRs: [String] = []
    var dnsServers: [String] = ["1.1.1.1", "8.8.8.8"]
    var enableUdpRelay: Bool = false
    var udpgwPort: Int = 7300
    var proxyJump: String = ""
    /// A jump host set field by field (see `JumpHost`). Empty port, user and key mean 22, the
    /// VPS's user and the VPS's key. Saved only when set.
    var jumpHost: String = ""
    var jumpPort: Int = 0
    var jumpUser: String = ""
    var jumpKeyPath: String = ""
    var identityAgent: String = ""
    var portForwards: [PortForwardRule] = []

    /// Whether the connection goes through a jump host.
    var hasJumpHost: Bool { JumpHost.hasJump(self) }

    var enableFullVPN: Bool {
        get { proxyMode == .fullVPN }
        set {
            if newValue {
                proxyMode = .fullVPN
            } else if proxyMode == .fullVPN {
                proxyMode = .localOnly
            }
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, name, hostname, port, username, authMode, privateKeyPath
        case socksPort, httpProxyPort, proxyMode, enableFullVPN, vpnAllowed
        case sshPoolSize, autoReconnect, killSwitch
        case systemKillSwitch, allowPacDirectFallback, blockIPv6Dns
        case reconnectMaxDelaySeconds, autoFailoverAfterAttempts, hevConfig
        case sshKeepaliveIntervalSeconds, sshKeepaliveCountMax
        case bypassLAN, bypassChinaIPs, customBypassCIDRs, customProxyCIDRs, dnsServers
        case enableUdpRelay, udpgwPort
        case proxyJump, identityAgent, portForwards
        case jumpHost, jumpPort, jumpUser, jumpKeyPath
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = (try c.decodeIfPresent(String.self, forKey: .name) ?? "My VPS")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        hostname = (try c.decodeIfPresent(String.self, forKey: .hostname) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = (try c.decodeIfPresent(String.self, forKey: .username) ?? "root")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        authMode = try c.decodeIfPresent(AuthMode.self, forKey: .authMode) ?? .sshKey
        privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath) ?? ""
        let decodedSocks = try c.decodeIfPresent(Int.self, forKey: .socksPort) ?? 1088
        socksPort = decodedSocks
        httpProxyPort = try c.decodeIfPresent(Int.self, forKey: .httpProxyPort) ?? (decodedSocks == 1089 ? 1090 : 1089)
        if let mode = try c.decodeIfPresent(ProxyMode.self, forKey: .proxyMode) {
            proxyMode = mode
        } else {
            let legacyFull = try c.decodeIfPresent(Bool.self, forKey: .enableFullVPN) ?? true
            proxyMode = legacyFull ? .fullVPN : .localOnly
        }
        vpnAllowed = try c.decodeIfPresent(Bool.self, forKey: .vpnAllowed) ?? true
        let decodedPool = try c.decodeIfPresent(Int.self, forKey: .sshPoolSize) ?? 2
        sshPoolSize = max(1, min(4, decodedPool))
        autoReconnect = try c.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? true
        killSwitch = try c.decodeIfPresent(Bool.self, forKey: .killSwitch) ?? false
        systemKillSwitch = try c.decodeIfPresent(Bool.self, forKey: .systemKillSwitch) ?? false
        allowPacDirectFallback = try c.decodeIfPresent(Bool.self, forKey: .allowPacDirectFallback) ?? false
        blockIPv6Dns = try c.decodeIfPresent(Bool.self, forKey: .blockIPv6Dns) ?? false
        let decodedMaxDelay = try c.decodeIfPresent(Int.self, forKey: .reconnectMaxDelaySeconds) ?? 12
        reconnectMaxDelaySeconds = max(4, min(60, decodedMaxDelay))
        let decodedFailover = try c.decodeIfPresent(Int.self, forKey: .autoFailoverAfterAttempts) ?? 3
        autoFailoverAfterAttempts = max(1, min(20, decodedFailover))
        let keepalive = SshKeepaliveSettings(
            intervalSeconds: try c.decodeIfPresent(Int.self, forKey: .sshKeepaliveIntervalSeconds)
                ?? SshKeepaliveSettings.default.intervalSeconds,
            countMax: try c.decodeIfPresent(Int.self, forKey: .sshKeepaliveCountMax)
                ?? SshKeepaliveSettings.default.countMax
        )
        sshKeepaliveIntervalSeconds = keepalive.intervalSeconds
        sshKeepaliveCountMax = keepalive.countMax
        hevConfig = try c.decodeIfPresent(HevTunnelConfig.self, forKey: .hevConfig) ?? .default
        bypassLAN = try c.decodeIfPresent(Bool.self, forKey: .bypassLAN) ?? true
        bypassChinaIPs = try c.decodeIfPresent(Bool.self, forKey: .bypassChinaIPs) ?? false
        customBypassCIDRs = try c.decodeIfPresent([String].self, forKey: .customBypassCIDRs) ?? []
        customProxyCIDRs = try c.decodeIfPresent([String].self, forKey: .customProxyCIDRs) ?? []
        let decodedDns = try c.decodeIfPresent([String].self, forKey: .dnsServers) ?? ["1.1.1.1", "8.8.8.8"]
        dnsServers = decodedDns.isEmpty ? ["1.1.1.1", "8.8.8.8"] : decodedDns
        enableUdpRelay = try c.decodeIfPresent(Bool.self, forKey: .enableUdpRelay) ?? false
        let decodedUdpgw = try c.decodeIfPresent(Int.self, forKey: .udpgwPort) ?? 7300
        udpgwPort = (1...65535).contains(decodedUdpgw) ? decodedUdpgw : 7300
        proxyJump = try c.decodeIfPresent(String.self, forKey: .proxyJump) ?? ""
        jumpHost = (try c.decodeIfPresent(String.self, forKey: .jumpHost) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedJumpPort = try c.decodeIfPresent(Int.self, forKey: .jumpPort) ?? 0
        jumpPort = (1...65535).contains(decodedJumpPort) ? decodedJumpPort : 0
        jumpUser = (try c.decodeIfPresent(String.self, forKey: .jumpUser) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        jumpKeyPath = try c.decodeIfPresent(String.self, forKey: .jumpKeyPath) ?? ""
        identityAgent = try c.decodeIfPresent(String.self, forKey: .identityAgent) ?? ""
        portForwards = try c.decodeIfPresent([PortForwardRule].self, forKey: .portForwards) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(hostname, forKey: .hostname)
        try c.encode(port, forKey: .port)
        try c.encode(username, forKey: .username)
        try c.encode(authMode, forKey: .authMode)
        try c.encode(privateKeyPath, forKey: .privateKeyPath)
        try c.encode(socksPort, forKey: .socksPort)
        try c.encode(httpProxyPort, forKey: .httpProxyPort)
        try c.encode(proxyMode, forKey: .proxyMode)
        try c.encode(proxyMode == .fullVPN, forKey: .enableFullVPN)
        try c.encode(vpnAllowed, forKey: .vpnAllowed)
        try c.encode(sshPoolSize, forKey: .sshPoolSize)
        try c.encode(autoReconnect, forKey: .autoReconnect)
        try c.encode(killSwitch, forKey: .killSwitch)
        try c.encode(systemKillSwitch, forKey: .systemKillSwitch)
        try c.encode(allowPacDirectFallback, forKey: .allowPacDirectFallback)
        try c.encode(blockIPv6Dns, forKey: .blockIPv6Dns)
        try c.encode(reconnectMaxDelaySeconds, forKey: .reconnectMaxDelaySeconds)
        try c.encode(autoFailoverAfterAttempts, forKey: .autoFailoverAfterAttempts)
        try c.encode(sshKeepaliveIntervalSeconds, forKey: .sshKeepaliveIntervalSeconds)
        try c.encode(sshKeepaliveCountMax, forKey: .sshKeepaliveCountMax)
        try c.encode(hevConfig, forKey: .hevConfig)
        try c.encode(bypassLAN, forKey: .bypassLAN)
        try c.encode(bypassChinaIPs, forKey: .bypassChinaIPs)
        try c.encode(customBypassCIDRs, forKey: .customBypassCIDRs)
        try c.encode(customProxyCIDRs, forKey: .customProxyCIDRs)
        try c.encode(dnsServers, forKey: .dnsServers)
        try c.encode(enableUdpRelay, forKey: .enableUdpRelay)
        try c.encode(udpgwPort, forKey: .udpgwPort)
        try c.encode(proxyJump, forKey: .proxyJump)
        // Left out when empty, so a profile without a jump host is saved as before.
        if !jumpHost.isEmpty { try c.encode(jumpHost, forKey: .jumpHost) }
        if jumpPort != 0 { try c.encode(jumpPort, forKey: .jumpPort) }
        if !jumpUser.isEmpty { try c.encode(jumpUser, forKey: .jumpUser) }
        if !jumpKeyPath.isEmpty { try c.encode(jumpKeyPath, forKey: .jumpKeyPath) }
        try c.encode(identityAgent, forKey: .identityAgent)
        try c.encode(portForwards, forKey: .portForwards)
    }

    /// What a profile that is not used as a VPN shows in place of its connection mode.
    static let sshOnlyLabel = "SSH and files only"

    /// The reason a connect is refused when the profile is not used as a VPN.
    var vpnRefusal: String? {
        vpnAllowed ? nil : "\(name) is set to SSH and files only. Turn on Use as VPN in its settings to connect."
    }

    /// The profile's keepalive values, clamped to the supported ranges.
    var sshKeepalive: SshKeepaliveSettings {
        SshKeepaliveSettings(intervalSeconds: sshKeepaliveIntervalSeconds, countMax: sshKeepaliveCountMax)
    }

    static let idleTimeoutMinutesRange = 1...(HevTunnelConfig.readWriteTimeoutRangeMs.upperBound / 60_000)

    /// hev's idle (read-write) timeout in whole minutes, for the profile editor.
    var idleTimeoutMinutes: Int {
        get { max(Self.idleTimeoutMinutesRange.lowerBound, hevConfig.readWriteTimeoutMs / 60_000) }
        set {
            let minutes = max(Self.idleTimeoutMinutesRange.lowerBound, min(Self.idleTimeoutMinutesRange.upperBound, newValue))
            hevConfig.readWriteTimeoutMs = minutes * 60_000
        }
    }

    /// Returns a new profile initialized with the recommended fast & Tailscale-safe configuration.
    static func recommendedDefault() -> VPNProfile {
        var profile = VPNProfile()
        profile.apply(preset: .recommended)
        return profile
    }

    /// Applies a curated preset without altering server credentials, ports, DNS servers, or custom CIDRs.
    mutating func apply(preset: VPNProfilePreset) {
        sshPoolSize = 2
        autoReconnect = true
        killSwitch = true
        allowPacDirectFallback = false
        enableUdpRelay = false
        blockIPv6Dns = true
        bypassLAN = true

        switch preset {
        case .recommended:
            proxyMode = .fullVPN
            systemKillSwitch = false
            bypassChinaIPs = false
        case .chinaSplitTunnel:
            proxyMode = .fullVPN
            systemKillSwitch = false
            bypassChinaIPs = true
        case .strictKillSwitch:
            proxyMode = .fullVPN
            systemKillSwitch = true
            bypassChinaIPs = false
        case .systemProxy:
            proxyMode = .systemProxy
            systemKillSwitch = false
            bypassChinaIPs = false
        }
    }

    /// Identifies which preset matches the profile's current connection/tuning toggles, if any.
    var matchingPreset: VPNProfilePreset? {
        VPNProfilePreset.allCases.first { preset in
            var copy = self
            copy.apply(preset: preset)
            return copy.proxyMode == proxyMode
                && copy.autoReconnect == autoReconnect
                && copy.killSwitch == killSwitch
                && copy.systemKillSwitch == systemKillSwitch
                && copy.allowPacDirectFallback == allowPacDirectFallback
                && copy.enableUdpRelay == enableUdpRelay
                && copy.blockIPv6Dns == blockIPv6Dns
                && copy.bypassLAN == bypassLAN
                && copy.bypassChinaIPs == bypassChinaIPs
        }
    }

    /// Highlights manual toggle combinations known to slow web browsing or conflict with Tailscale.
    func configurationWarnings() -> [String] {
        var warnings: [String] = []
        if enableUdpRelay {
            warnings.append("Full UDP Relay forces Chrome/Safari HTTP/3 QUIC over a single TCP stream, which can slow web browsing. Leave OFF unless an app requires non-DNS UDP.")
        }
        if proxyMode == .fullVPN && systemKillSwitch {
            warnings.append("System Kill Switch blocks Tailscale peer IPs (100.64.0.0/10) and non-tunnel IPv6 while connected.")
        }
        if proxyMode == .fullVPN && !blockIPv6Dns {
            warnings.append("Block IPv6 DNS is recommended on IPv4-only VPSes so lookups do not wait on AAAA queries.")
        }
        if killSwitch && allowPacDirectFallback {
            warnings.append("Allow PAC DIRECT fallback can bypass Proxy Kill Switch for PAC clients during SSH reconnects.")
        }
        return warnings
    }
}

enum KeychainHelper {
    private static let service = "com.swiftsshvpn.secret"

    static func load(account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: kCFBooleanTrue as Any
        ]
        var item: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return ""
        }
        return str
    }

    static func save(_ value: String, account: String) {
        if value.isEmpty {
            delete(account: account)
            return
        }
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let match: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account
            ]
            SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

@MainActor
final class ProfileStore: ObservableObject {
    @Published var profiles: [VPNProfile] = [] {
        didSet { save() }
    }
    @Published var selectedProfileId: UUID? {
        didSet {
            UserDefaults.standard.set(selectedProfileId?.uuidString, forKey: "selectedProfileId")
        }
    }
    @Published var autoConnectOnLaunch: Bool = UserDefaults.standard.bool(forKey: "autoConnectOnLaunch") {
        didSet {
            UserDefaults.standard.set(autoConnectOnLaunch, forKey: "autoConnectOnLaunch")
        }
    }
    @Published var autoFailover: Bool = UserDefaults.standard.bool(forKey: "autoFailover") {
        didSet {
            UserDefaults.standard.set(autoFailover, forKey: "autoFailover")
        }
    }
    /// Lets `swiftsshvpnctl` control the app through a socket only this macOS user can open.
    @Published var allowCommandLineControl: Bool = UserDefaults.standard.bool(forKey: "allowCommandLineControl") {
        didSet {
            UserDefaults.standard.set(allowCommandLineControl, forKey: "allowCommandLineControl")
        }
    }
    @Published var launchAtLogin: Bool = false

    func setLaunchAtLogin(_ enabled: Bool) -> Error? {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
                launchAtLogin = (SMAppService.mainApp.status == .enabled)
                return nil
            } catch {
                launchAtLogin = (SMAppService.mainApp.status == .enabled)
                return error
            }
        }
        return nil
    }

    static var supportDirectory: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".swiftsshvpn", isDirectory: true)
        let dir = base.appendingPathComponent("SwiftSshVPN", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var fileURL: URL {
        ProfileStore.supportDirectory.appendingPathComponent("profiles.json")
    }

    var knownHostsPath: String {
        ProfileStore.supportDirectory.appendingPathComponent("known_hosts").path
    }

    init() {
        load()
    }

    var selectedProfile: VPNProfile? {
        guard let selectedProfileId else { return profiles.first }
        return profiles.first(where: { $0.id == selectedProfileId }) ?? profiles.first
    }

    func upsert(_ profile: VPNProfile) {
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx] = profile
        } else {
            profiles.append(profile)
        }
        if selectedProfileId == nil {
            selectedProfileId = profile.id
        }
    }

    func delete(_ profile: VPNProfile) {
        KeychainHelper.delete(account: "\(profile.id.uuidString).password")
        KeychainHelper.delete(account: "\(profile.id.uuidString).passphrase")
        profiles.removeAll { $0.id == profile.id }
        if selectedProfileId == profile.id {
            selectedProfileId = profiles.first?.id
        }
    }

    func password(for profile: VPNProfile) -> String {
        KeychainHelper.load(account: "\(profile.id.uuidString).password")
    }

    func setPassword(_ password: String, for profile: VPNProfile) {
        KeychainHelper.save(password, account: "\(profile.id.uuidString).password")
    }

    func passphrase(for profile: VPNProfile) -> String {
        KeychainHelper.load(account: "\(profile.id.uuidString).passphrase")
    }

    func setPassphrase(_ passphrase: String, for profile: VPNProfile) {
        KeychainHelper.save(passphrase, account: "\(profile.id.uuidString).passphrase")
    }

    // MARK: - Export and import

    /// The known_hosts files whose lines go into an export: the app's own, then the user's.
    var exportKnownHostsFiles: [String] { [knownHostsPath, SshKeyDiscovery.userKnownHostsPath] }

    /// An export of `selection`, or of every profile.
    func exportProfiles(_ selection: [VPNProfile]? = nil) throws -> Data {
        try ProfileTransfer.export(selection ?? profiles, knownHostsFiles: exportKnownHostsFiles, build: BuildInfo.commit)
    }

    /// What importing the export files, or folders of them, at `urls` would do; changes nothing.
    func planImport(_ urls: [URL], policy: ProfileImportPolicy) throws -> ProfileImportPlan {
        let (file, passedOver) = try ProfileTransfer.readAll(urls)
        let known = (try? String(contentsOfFile: knownHostsPath, encoding: .utf8)) ?? ""
        var plan = ProfileTransfer.plan(file, into: profiles, policy: policy, existingKnownHosts: known)
        plan.passedOver = passedOver
        return plan
    }

    /// Applies a plan from `planImport`: the profile list, then the new host keys.
    func applyImport(_ plan: ProfileImportPlan) throws {
        profiles = plan.profiles
        if selectedProfileId == nil { selectedProfileId = profiles.first?.id }
        guard !plan.newKnownHosts.isEmpty else { return }
        let url = URL(fileURLWithPath: knownHostsPath)
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        text += plan.newKnownHosts.joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func load() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([VPNProfile].self, from: data) {
            profiles = decoded
        }
        if let idStr = UserDefaults.standard.string(forKey: "selectedProfileId"),
           let id = UUID(uuidString: idStr) {
            selectedProfileId = id
        } else {
            selectedProfileId = profiles.first?.id
        }
        if #available(macOS 13.0, *) {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(profiles) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
