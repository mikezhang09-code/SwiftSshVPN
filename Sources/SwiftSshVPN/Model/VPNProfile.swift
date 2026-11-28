import Foundation
import Security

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
    var enableFullVPN: Bool = true
    var sshPoolSize: Int = 2
    var autoReconnect: Bool = true
    var killSwitch: Bool = false
    var portForwards: [PortForwardRule] = []

    enum CodingKeys: String, CodingKey {
        case id, name, hostname, port, username, authMode, privateKeyPath, socksPort, enableFullVPN, sshPoolSize, autoReconnect, killSwitch, portForwards
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "My VPS"
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? "root"
        authMode = try c.decodeIfPresent(AuthMode.self, forKey: .authMode) ?? .sshKey
        privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath) ?? ""
        socksPort = try c.decodeIfPresent(Int.self, forKey: .socksPort) ?? 1088
        enableFullVPN = try c.decodeIfPresent(Bool.self, forKey: .enableFullVPN) ?? true
        let decodedPool = try c.decodeIfPresent(Int.self, forKey: .sshPoolSize) ?? 2
        sshPoolSize = max(1, min(4, decodedPool))
        autoReconnect = try c.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? true
        killSwitch = try c.decodeIfPresent(Bool.self, forKey: .killSwitch) ?? false
        portForwards = try c.decodeIfPresent([PortForwardRule].self, forKey: .portForwards) ?? []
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
    }

    private func save() {
        if let data = try? JSONEncoder().encode(profiles) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
