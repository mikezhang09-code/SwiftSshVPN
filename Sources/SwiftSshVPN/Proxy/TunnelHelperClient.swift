import Foundation

/// Launches and supervises the root `vpn-helper.sh` process that manages the macOS
/// `utun` interface, split default routes, VPS bypass route, and DNS settings.
final class TunnelHelperClient: @unchecked Sendable {
    private var controlDir: URL?
    private var monitorTask: Task<Void, Never>?
    private var stopping = false

    var onLog: ((String) -> Void)?
    var onUnexpectedStop: ((String) -> Void)?

    private static func findResource(named name: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: nil) {
            return url
        }
        if let url = Bundle.module.url(forResource: name, withExtension: nil) {
            return url
        }
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let direct = execDir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: direct.path) {
            return direct
        }
        return nil
    }

    func start(socksPort: UInt16, vpsIP: String, ipv6TcpEnabled: Bool = true) async throws -> String {
        guard let hevUrl = TunnelHelperClient.findResource(named: "hev-socks5-tunnel"),
              let helperUrl = TunnelHelperClient.findResource(named: "vpn-helper.sh") else {
            throw NSError(
                domain: "TunnelHelperClient",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Bundled hev-socks5-tunnel or vpn-helper.sh resource not found"]
            )
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftsshvpn-\(getuid())-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.controlDir = dir

        let pid = ProcessInfo.processInfo.processIdentifier
        let cmd = [
            "/bin/bash",
            shellEscape(helperUrl.path),
            shellEscape(hevUrl.path),
            "\(socksPort)",
            shellEscape(vpsIP),
            shellEscape(dir.path),
            "\(pid)",
            ipv6TcpEnabled ? "1" : "0"
        ].joined(separator: " ") + " >/dev/null 2>&1 </dev/null &"

        let appleScript = "do shell script \"\(appleScriptEscape(cmd))\" with administrator privileges"
        try await runOsascript(appleScript)

        // Wait for helper to write `running:<utunN>` or `error:<reason>`
        let statusFile = dir.appendingPathComponent("status")
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let text = try? String(contentsOf: statusFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines) {
                if text.hasPrefix("running:") {
                    let iface = String(text.dropFirst("running:".count))
                    startMonitor(dir: dir)
                    return iface
                }
                if text.hasPrefix("error:") {
                    let msg = String(text.dropFirst("error:".count))
                    stop()
                    throw NSError(domain: "TunnelHelperClient", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
                }
                if text == "stopped" {
                    stop()
                    throw NSError(domain: "TunnelHelperClient", code: 3, userInfo: [NSLocalizedDescriptionKey: "Tunnel helper stopped prematurely"])
                }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        stop()
        throw NSError(domain: "TunnelHelperClient", code: 4, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for utun interface"])
    }

    func stop() {
        stopping = true
        monitorTask?.cancel()
        monitorTask = nil
        guard let dir = controlDir else { return }
        let stopFile = dir.appendingPathComponent("stop")
        FileManager.default.createFile(atPath: stopFile.path, contents: Data())

        let statusFile = dir.appendingPathComponent("status")
        Task.detached { [weak self] in
            let deadline = Date().addingTimeInterval(3.0)
            while Date() < deadline {
                let status = (try? String(contentsOf: statusFile, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if status == "stopped" || status == nil {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            try? FileManager.default.removeItem(at: dir)
            self?.controlDir = nil
        }
    }

    private func startMonitor(dir: URL) {
        monitorTask?.cancel()
        let statusFile = dir.appendingPathComponent("status")
        let logFile = dir.appendingPathComponent("helper.log")
        var lastLogOffset: UInt64 = 0

        monitorTask = Task.detached { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, !Task.isCancelled else { return }

                if let handle = try? FileHandle(forReadingFrom: logFile) {
                    let fileSize = (try? handle.seekToEnd()) ?? 0
                    if fileSize < lastLogOffset {
                        lastLogOffset = 0
                    }
                    if fileSize > lastLogOffset {
                        try? handle.seek(toOffset: lastLogOffset)
                        if let deltaData = try? handle.readToEnd(), !deltaData.isEmpty,
                           let delta = String(data: deltaData, encoding: .utf8) {
                            lastLogOffset += UInt64(deltaData.count)
                            for line in delta.split(separator: "\n") {
                                self.onLog?(String(line))
                            }
                        }
                    }
                    try? handle.close()
                }

                if let status = try? String(contentsOf: statusFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines) {
                    if !self.stopping && (status == "stopped" || status.hasPrefix("error:")) {
                        self.onUnexpectedStop?(status)
                        return
                    }
                }
            }
        }
    }

    private func runOsascript(_ script: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", script]
                let errPipe = Pipe()
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        cont.resume()
                    } else {
                        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                        let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            ?? "Administrator authorization cancelled"
                        cont.resume(throwing: NSError(domain: "TunnelHelperClient", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg]))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func shellEscape(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func appleScriptEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
