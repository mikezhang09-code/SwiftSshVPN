import Foundation

struct SshConfigHostEntry: Identifiable, Hashable {
    let id = UUID()
    let alias: String
    let hostname: String
    let port: Int
    let username: String
    let identityFile: String
    let proxyJump: String
    let identityAgent: String

    func toVPNProfile(socksPort: Int = 1088, httpProxyPort: Int = 1089) -> VPNProfile {
        var profile = VPNProfile()
        profile.name = alias
        profile.hostname = hostname
        profile.port = port
        profile.username = username
        profile.authMode = .sshKey
        profile.privateKeyPath = identityFile
        profile.proxyJump = proxyJump
        profile.identityAgent = identityAgent
        profile.socksPort = socksPort
        profile.httpProxyPort = httpProxyPort
        return profile
    }
}

/// Lightweight parser for OpenSSH `~/.ssh/config` (and `Include` files inside `~/.ssh/`)
/// to import host definitions into `VPNProfile`.
enum SshConfigParser {
    static var defaultConfigURL: URL {
        SshKeyDiscovery.sshDirectory.appendingPathComponent("config")
    }

    static func parseDefaultConfig() -> [SshConfigHostEntry] {
        guard FileManager.default.fileExists(atPath: defaultConfigURL.path) else { return [] }
        var visited = Set<String>()
        return parseFile(at: defaultConfigURL, visited: &visited)
    }

    static func parse(contents: String, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [SshConfigHostEntry] {
        var visited = Set<String>()
        return parseText(contents, baseDirectory: defaultConfigURL.deletingLastPathComponent(), homeDirectory: homeDirectory, visited: &visited)
    }

    private static func parseFile(at url: URL, visited: inout Set<String>) -> [SshConfigHostEntry] {
        let canonical = url.standardizedFileURL.path
        guard visited.insert(canonical).inserted,
              let contents = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        return parseText(
            contents,
            baseDirectory: url.deletingLastPathComponent(),
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
            visited: &visited
        )
    }

    private struct MutableBlock {
        var patterns: [String]
        var hostname: String?
        var port: Int?
        var user: String?
        var identityFile: String?
        var proxyJump: String?
        var identityAgent: String?
    }

    private static func parseText(
        _ text: String,
        baseDirectory: URL,
        homeDirectory: URL,
        visited: inout Set<String>
    ) -> [SshConfigHostEntry] {
        var blocks: [MutableBlock] = []
        var globalDefaults = MutableBlock(patterns: ["*"])
        var current: MutableBlock?
        var ignoredMatchBlock = false
        var includedEntries: [SshConfigHostEntry] = []

        func flushCurrent() {
            guard let block = current else { return }
            if block.patterns == ["*"] {
                if let u = block.user { globalDefaults.user = globalDefaults.user ?? u }
                if let p = block.port { globalDefaults.port = globalDefaults.port ?? p }
                if let idf = block.identityFile { globalDefaults.identityFile = globalDefaults.identityFile ?? idf }
                if let pj = block.proxyJump { globalDefaults.proxyJump = globalDefaults.proxyJump ?? pj }
                if let ia = block.identityAgent { globalDefaults.identityAgent = globalDefaults.identityAgent ?? ia }
            } else {
                blocks.append(block)
            }
            current = nil
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = stripComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            guard let (key, value) = splitKeyValue(line) else { continue }
            let lowerKey = key.lowercased()

            if lowerKey == "host" {
                flushCurrent()
                ignoredMatchBlock = false
                let patterns = value.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                current = MutableBlock(patterns: patterns)
                continue
            }

            if lowerKey == "match" {
                flushCurrent()
                ignoredMatchBlock = true
                continue
            }

            if lowerKey == "include" && current == nil {
                for pattern in value.split(whereSeparator: { $0.isWhitespace }).map(String.init) {
                    for url in expandIncludePattern(pattern, baseDirectory: baseDirectory, homeDirectory: homeDirectory) {
                        includedEntries.append(contentsOf: parseFile(at: url, visited: &visited))
                    }
                }
                continue
            }

            guard !ignoredMatchBlock else { continue }
            if current == nil {
                current = MutableBlock(patterns: ["*"])
            }

            switch lowerKey {
            case "hostname":
                if current?.hostname == nil {
                    current?.hostname = unquote(value)
                }
            case "port":
                if current?.port == nil, let p = Int(unquote(value)), (1...65535).contains(p) {
                    current?.port = p
                }
            case "user":
                if current?.user == nil {
                    current?.user = unquote(value)
                }
            case "identityfile":
                if current?.identityFile == nil {
                    current?.identityFile = expandPath(unquote(value), homeDirectory: homeDirectory)
                }
            case "proxyjump":
                if current?.proxyJump == nil {
                    let pj = unquote(value)
                    current?.proxyJump = (pj.lowercased() == "none") ? "" : pj
                }
            case "identityagent":
                if current?.identityAgent == nil {
                    let raw = unquote(value)
                    if raw.lowercased() == "none" {
                        current?.identityAgent = "none"
                    } else if raw.uppercased() == "SSH_AUTH_SOCK" {
                        current?.identityAgent = ""
                    } else {
                        current?.identityAgent = expandPath(raw, homeDirectory: homeDirectory)
                    }
                }
            default:
                break
            }
        }
        flushCurrent()

        let defaultUser = globalDefaults.user ?? NSUserName()
        var entries: [SshConfigHostEntry] = includedEntries
        var seenAliases = Set(entries.map(\.alias))

        for block in blocks {
            for alias in block.patterns {
                if alias.contains("*") || alias.contains("?") || alias.hasPrefix("!") {
                    continue
                }
                guard seenAliases.insert(alias).inserted else { continue }
                let resolvedHost = (block.hostname ?? alias)
                    .replacingOccurrences(of: "%h", with: alias)
                guard !resolvedHost.isEmpty else { continue }
                let entry = SshConfigHostEntry(
                    alias: alias,
                    hostname: resolvedHost,
                    port: block.port ?? globalDefaults.port ?? 22,
                    username: block.user ?? defaultUser,
                    identityFile: block.identityFile ?? globalDefaults.identityFile ?? "",
                    proxyJump: block.proxyJump ?? globalDefaults.proxyJump ?? "",
                    identityAgent: block.identityAgent ?? globalDefaults.identityAgent ?? ""
                )
                entries.append(entry)
            }
        }
        return entries
    }

    private static func stripComment(_ line: String) -> String {
        var inQuotes = false
        for idx in line.indices {
            let ch = line[idx]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "#" && !inQuotes {
                return String(line[..<idx])
            }
        }
        return line
    }

    private static func splitKeyValue(_ line: String) -> (String, String)? {
        if let wsIdx = line.firstIndex(where: { $0.isWhitespace || $0 == "=" }) {
            let key = String(line[..<wsIdx]).trimmingCharacters(in: .whitespaces)
            var rest = line[wsIdx...].trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("=") {
                rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            guard !key.isEmpty, !rest.isEmpty else { return nil }
            return (key, rest)
        }
        return nil
    }

    private static func unquote(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""), trimmed.count >= 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    static func expandPath(_ path: String, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        if path == "~" {
            return homeDirectory.path
        }
        if path.hasPrefix("~/") {
            return homeDirectory.appendingPathComponent(String(path.dropFirst(2))).path
        }
        return path
    }

    private static func expandIncludePattern(_ pattern: String, baseDirectory: URL, homeDirectory: URL) -> [URL] {
        let expanded = expandPath(unquote(pattern), homeDirectory: homeDirectory)
        let resolvedURL: URL
        if expanded.hasPrefix("/") {
            resolvedURL = URL(fileURLWithPath: expanded)
        } else {
            resolvedURL = baseDirectory.appendingPathComponent(expanded)
        }
        let dir = resolvedURL.deletingLastPathComponent()
        let filePattern = resolvedURL.lastPathComponent
        guard filePattern.contains("*") || filePattern.contains("?") else {
            return FileManager.default.fileExists(atPath: resolvedURL.path) ? [resolvedURL] : []
        }
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        let regexStr = "^" + NSRegularExpression.escapedPattern(for: filePattern)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".") + "$"
        guard let regex = try? NSRegularExpression(pattern: regexStr) else { return [] }
        return items.filter { url in
            let name = url.lastPathComponent
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            return regex.firstMatch(in: name, range: range) != nil
        }.sorted { $0.path < $1.path }
    }
}
