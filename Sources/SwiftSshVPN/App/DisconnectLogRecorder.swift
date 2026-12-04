import Foundation

/// Writes persistent log snapshots to disk whenever a tunnel interruption, worker drop,
/// reconnect attempt, or disconnect occurs, with automatic size-based rotation.
enum DisconnectLogRecorder {
    static let maxLogFileBytes: UInt64 = 2_097_152

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Resolves writable log destinations:
    /// - Primary: `<repo>/logs/disconnects.log` (via `SwiftSshVPNSourceRoot` in Info.plist or walking up from `bundleURL`)
    ///   so logs sit directly in the workspace for inspection.
    /// - Fallback/mirror: `~/Library/Logs/SwiftSshVPN/disconnects.log`.
    /// Returns empty inside unit-test hosts so test runs never touch user or workspace logs.
    static func defaultLogFiles(
        bundleURL: URL = Bundle.main.bundleURL,
        sourceRootOverride: String? = Bundle.main.object(forInfoDictionaryKey: "SwiftSshVPNSourceRoot") as? String,
        fileManager: FileManager = .default
    ) -> [URL] {
        if NSClassFromString("XCTestCase") != nil {
            return []
        }

        var urls: [URL] = []

        if let repoRoot = resolvedRepoRoot(bundleURL: bundleURL, sourceRootOverride: sourceRootOverride, fileManager: fileManager) {
            let repoLog = repoRoot
                .appendingPathComponent("logs", isDirectory: true)
                .appendingPathComponent("disconnects.log")
            urls.append(repoLog)
        }

        if let libDir = fileManager.urls(for: .libraryDirectory, in: .userDomainMask).first {
            let libLog = libDir
                .appendingPathComponent("Logs", isDirectory: true)
                .appendingPathComponent("SwiftSshVPN", isDirectory: true)
                .appendingPathComponent("disconnects.log")
            if !urls.contains(where: { $0.standardizedFileURL == libLog.standardizedFileURL }) {
                urls.append(libLog)
            }
        }
        return urls
    }

    static func resolvedRepoRoot(
        bundleURL: URL,
        sourceRootOverride: String?,
        fileManager: FileManager = .default
    ) -> URL? {
        if let sourceRootOverride, !sourceRootOverride.isEmpty {
            let candidate = URL(fileURLWithPath: sourceRootOverride, isDirectory: true).standardizedFileURL
            if fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return findRepoRoot(startingAt: bundleURL, fileManager: fileManager)
    }

    static func findRepoRoot(startingAt startURL: URL, fileManager: FileManager = .default) -> URL? {
        var current = startURL.standardizedFileURL
        for _ in 0..<8 {
            let pkg = current.appendingPathComponent("Package.swift")
            let git = current.appendingPathComponent(".git")
            if fileManager.fileExists(atPath: pkg.path), fileManager.fileExists(atPath: git.path) {
                return current
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return nil
    }

    static func formatRecord(
        event: String,
        reason: String,
        profileName: String?,
        endpoint: String?,
        mode: String?,
        utunName: String?,
        bytesSent: UInt64,
        bytesReceived: UInt64,
        logs: [String],
        build: String = BuildInfo.commit,
        timestamp: Date = Date()
    ) -> String {
        let ts = isoFormatter.string(from: timestamp)
        let profileText = profileName ?? "none"
        let endpointText = endpoint ?? "none"
        let modeText = mode ?? "none"
        let utunText = utunName ?? "none"

        var lines: [String] = [
            "===== [\(ts)] EVENT: \(event) =====",
            "reason: \(reason)",
            "profile: \(profileText) (\(endpointText)) | mode: \(modeText) | utun: \(utunText) | tx: \(bytesSent) | rx: \(bytesReceived) | build: \(build)",
            "--- recent logs (\(logs.count) lines) ---"
        ]
        lines.append(contentsOf: logs)
        lines.append("============================================================")
        return lines.joined(separator: "\n") + "\n\n"
    }

    static func appendSnapshot(
        _ content: String,
        to fileURL: URL,
        maxBytes: UInt64 = maxLogFileBytes,
        fileManager: FileManager = .default
    ) throws {
        let dir = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)

        if let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? UInt64,
           size >= maxBytes {
            let rotated = fileURL.appendingPathExtension("1")
            try? fileManager.removeItem(at: rotated)
            try? fileManager.moveItem(at: fileURL, to: rotated)
        }

        let data = Data(content.utf8)
        if !fileManager.fileExists(atPath: fileURL.path) {
            try data.write(to: fileURL, options: .atomic)
            return
        }

        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    @discardableResult
    static func writeToDefaultLocations(
        event: String,
        reason: String,
        profileName: String?,
        endpoint: String?,
        mode: String?,
        utunName: String?,
        bytesSent: UInt64,
        bytesReceived: UInt64,
        logs: [String],
        destinations: [URL] = defaultLogFiles()
    ) -> [URL] {
        guard !destinations.isEmpty else { return [] }
        let record = formatRecord(
            event: event,
            reason: reason,
            profileName: profileName,
            endpoint: endpoint,
            mode: mode,
            utunName: utunName,
            bytesSent: bytesSent,
            bytesReceived: bytesReceived,
            logs: logs
        )
        var written: [URL] = []
        for url in destinations {
            if (try? appendSnapshot(record, to: url)) != nil {
                written.append(url)
            }
        }
        return written
    }
}
