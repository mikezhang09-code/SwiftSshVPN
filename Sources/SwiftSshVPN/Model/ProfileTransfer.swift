import Foundation

/// A file of exported profiles: their settings, and the known_hosts lines of their servers and
/// jump hosts, so another Mac (or this one, later) trusts the same keys. Passwords, passphrases
/// and private keys are never in it; key files are referred to by path only.
struct ProfileExportFile: Codable, Equatable {
    static let formatName = "swiftsshvpn-profiles"
    static let currentVersion = 1

    var format: String = ProfileExportFile.formatName
    var version: Int = ProfileExportFile.currentVersion
    /// ISO 8601, for people reading the file.
    var exportedAt: String?
    /// The app build that wrote it.
    var build: String?
    var profiles: [VPNProfile]
    var knownHosts: [String] = []
}

/// What an import would do, worked out before anything is changed.
struct ProfileImportPlan: Equatable {
    /// The profile list after the import, in order: existing ones first, new ones after.
    var profiles: [VPNProfile]
    /// Files in a chosen folder that are not profile exports.
    var passedOver: [String] = []
    var added: [String] = []
    var replaced: [String] = []
    var skipped: [String] = []
    /// known_hosts lines to add to the app's file.
    var newKnownHosts: [String] = []
    /// Things to fix by hand, such as a key file that is not on this Mac.
    var warnings: [String] = []

    var summary: String {
        var parts = ["\(added.count) added"]
        if !replaced.isEmpty { parts.append("\(replaced.count) replaced") }
        if !skipped.isEmpty { parts.append("\(skipped.count) skipped (already here)") }
        if !newKnownHosts.isEmpty { parts.append("\(newKnownHosts.count) host key(s) added") }
        return parts.joined(separator: ", ")
    }
}

enum ProfileImportPolicy: String, CaseIterable {
    /// Leave a profile with the same name as it is.
    case skip
    /// Overwrite a profile with the same name, keeping its saved password and passphrase.
    case replace
    /// Add the imported one as well, with " (2)" and so on after its name.
    case keepBoth = "keep-both"
}

enum ProfileTransferError: Error, LocalizedError, Equatable {
    case notAnExport
    case newerVersion(Int)
    case noProfiles
    case missing(String)
    case noExportIn(String)

    var errorDescription: String? {
        switch self {
        case .notAnExport: return "This file is not a SwiftSshVPN profile export."
        case .newerVersion(let version): return "This file was exported by a newer SwiftSshVPN (format \(version)); update the app to import it."
        case .noProfiles: return "The file has no profiles."
        case .missing(let path): return "\(path) does not exist."
        case .noExportIn(let name): return "\(name) has no SwiftSshVPN profile export in it."
        }
    }
}

enum ProfileTransfer {
    // MARK: - Export

    static func export(
        _ profiles: [VPNProfile],
        knownHostsFiles: [String],
        build: String,
        now: Date = Date()
    ) throws -> Data {
        let formatter = ISO8601DateFormatter()
        let file = ProfileExportFile(
            exportedAt: formatter.string(from: now),
            build: build,
            profiles: profiles,
            knownHosts: knownHostsLines(for: endpoints(of: profiles), files: knownHostsFiles)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(file)
    }

    /// Every server and jump host the profiles connect to, as (host, port).
    static func endpoints(of profiles: [VPNProfile]) -> [(host: String, port: Int)] {
        var result: [(host: String, port: Int)] = []
        for profile in profiles {
            let host = profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            if !host.isEmpty { result.append((host, profile.port)) }
            if let jump = JumpHost.structured(profile) { result.append((jump.host, jump.port)) }
            if let text = JumpHost.freeText(profile) {
                for part in text.split(separator: ",") {
                    if let hop = JumpHost.parseHop(String(part)) { result.append((hop.host, hop.port)) }
                }
            }
        }
        return result
    }

    /// The plain (unhashed) known_hosts lines that name one of `endpoints`, each once.
    static func knownHostsLines(for endpoints: [(host: String, port: Int)], files: [String]) -> [String] {
        let wanted = Set(endpoints.map { knownHostsName($0.host, $0.port) })
        guard !wanted.isEmpty else { return [] }
        var seen = Set<String>()
        var lines: [String] = []
        for path in files {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix("|"),
                      let names = line.split(separator: " ").first.map(String.init) else { continue }
                // A marker such as @cert-authority or @revoked is not a plain host key.
                guard !names.hasPrefix("@") else { continue }
                let matches = names.split(separator: ",").contains { wanted.contains($0.lowercased()) }
                if matches, seen.insert(line).inserted { lines.append(line) }
            }
        }
        return lines
    }

    /// How known_hosts names a host: `host` on port 22, `[host]:port` on others.
    static func knownHostsName(_ host: String, _ port: Int) -> String {
        let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return port == 22 ? clean : "[\(clean)]:\(port)"
    }

    // MARK: - Import

    /// Reads an export file. A bare list of profiles, such as the app's own profiles.json, is
    /// accepted too.
    static func read(_ data: Data) throws -> ProfileExportFile {
        let decoder = JSONDecoder()
        if let file = try? decoder.decode(ProfileExportFile.self, from: data) {
            guard file.format == ProfileExportFile.formatName else { throw ProfileTransferError.notAnExport }
            guard file.version <= ProfileExportFile.currentVersion else { throw ProfileTransferError.newerVersion(file.version) }
            guard !file.profiles.isEmpty else { throw ProfileTransferError.noProfiles }
            return file
        }
        if let profiles = try? decoder.decode([VPNProfile].self, from: data) {
            guard !profiles.isEmpty else { throw ProfileTransferError.noProfiles }
            return ProfileExportFile(profiles: profiles)
        }
        throw ProfileTransferError.notAnExport
    }

    /// Reads every export among `urls`. A folder stands for the files directly in it (not its
    /// subfolders or hidden files). Files in a folder that are not exports are passed over and
    /// named in `passedOver`; a file chosen on its own that is not an export is an error.
    /// Profiles and host keys are put together in the order found.
    static func readAll(_ urls: [URL]) throws -> (file: ProfileExportFile, passedOver: [String]) {
        var profiles: [VPNProfile] = []
        var knownHosts: [String] = []
        var passedOver: [String] = []
        var readAny = false
        let fm = FileManager.default
        for url in urls {
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isFolder) else {
                throw ProfileTransferError.missing(url.path)
            }
            let files: [URL]
            if isFolder.boolValue {
                let children = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                                            options: [.skipsHiddenFiles])) ?? []
                files = children
                    .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            } else {
                files = [url]
            }
            for file in files {
                do {
                    // Export files are small; anything large is something else.
                    let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    guard size <= 16 * 1024 * 1024 else { throw ProfileTransferError.notAnExport }
                    let read = try self.read(Data(contentsOf: file))
                    profiles += read.profiles
                    knownHosts += read.knownHosts
                    readAny = true
                } catch {
                    guard isFolder.boolValue else { throw error }
                    passedOver.append(file.lastPathComponent)
                }
            }
        }
        guard readAny else {
            throw urls.count == 1 ? ProfileTransferError.noExportIn(urls[0].lastPathComponent) : ProfileTransferError.notAnExport
        }
        return (ProfileExportFile(profiles: profiles, knownHosts: knownHosts), passedOver)
    }

    /// Works out the import. Profiles are matched by name, ignoring case. A replaced profile
    /// keeps its own id, so its saved password and passphrase stay with it.
    static func plan(
        _ file: ProfileExportFile,
        into existing: [VPNProfile],
        policy: ProfileImportPolicy,
        existingKnownHosts: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> ProfileImportPlan {
        var result = existing
        var plan = ProfileImportPlan(profiles: [])
        var usedIds = Set(existing.map(\.id))
        var seenInFile = Set<String>()

        for incoming in file.profiles {
            var profile = incoming
            let key = profile.name.lowercased()
            // The same name twice in one file: the first one counts.
            guard seenInFile.insert(key).inserted else {
                plan.skipped.append(profile.name)
                continue
            }
            if let index = result.firstIndex(where: { $0.name.lowercased() == key }) {
                switch policy {
                case .skip:
                    plan.skipped.append(profile.name)
                    continue
                case .replace:
                    profile.id = result[index].id
                    result[index] = profile
                    plan.replaced.append(profile.name)
                case .keepBoth:
                    profile.name = freeName(profile.name, among: result.map(\.name))
                    profile.id = usedIds.contains(profile.id) ? UUID() : profile.id
                    result.append(profile)
                    plan.added.append(profile.name)
                }
            } else {
                if usedIds.contains(profile.id) { profile.id = UUID() }
                result.append(profile)
                plan.added.append(profile.name)
            }
            usedIds.insert(profile.id)
            plan.warnings += warnings(for: profile, fileExists: fileExists)
        }
        plan.profiles = result

        let have = Set(existingKnownHosts.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) })
        var added = Set<String>()
        for line in file.knownHosts {
            let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isPlausibleKnownHostsLine(clean), !have.contains(clean), added.insert(clean).inserted else { continue }
            plan.newKnownHosts.append(clean)
        }
        return plan
    }

    /// Only `names keytype base64` lines are taken from a file, nothing that could change
    /// how other hosts are trusted.
    static func isPlausibleKnownHostsLine(_ line: String) -> Bool {
        let fields = line.split(separator: " ")
        guard fields.count >= 3, !line.hasPrefix("@"), !line.hasPrefix("#"), !line.contains("\t") else { return false }
        let names = fields[0]
        guard !names.contains("*"), !names.contains("?"), !names.hasPrefix("!") else { return false }
        let type = fields[1]
        guard type.hasPrefix("ssh-") || type.hasPrefix("ecdsa-") || type.hasPrefix("sk-") else { return false }
        return Data(base64Encoded: String(fields[2])) != nil
    }

    static func warnings(for profile: VPNProfile, fileExists: (String) -> Bool) -> [String] {
        var result: [String] = []
        let key = profile.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if profile.authMode == .sshKey, !key.isEmpty, !fileExists(SshConfigParser.expandPath(key)) {
            result.append("\(profile.name): the key \(key) is not on this Mac; copy it there or pick another key.")
        }
        let jumpKey = profile.jumpKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !jumpKey.isEmpty, !fileExists(SshConfigParser.expandPath(jumpKey)) {
            result.append("\(profile.name): the jump host key \(jumpKey) is not on this Mac.")
        }
        if profile.authMode == .password {
            result.append("\(profile.name): passwords are not exported; enter it in the profile's settings.")
        }
        if let problem = JumpHost.validationError(profile) {
            result.append("\(profile.name): \(problem)")
        }
        return result
    }

    /// `name (2)`, `name (3)` and so on: the first that is not taken.
    static func freeName(_ name: String, among names: [String]) -> String {
        let taken = Set(names.map { $0.lowercased() })
        var number = 2
        while taken.contains("\(name) (\(number))".lowercased()) { number += 1 }
        return "\(name) (\(number))"
    }
}
