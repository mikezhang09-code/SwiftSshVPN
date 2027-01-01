import Foundation

/// Where the app listens: in its own folder in Application Support, next to its profiles.
public enum ControlPaths {
    public static func socket(supportDirectory: URL) -> String {
        supportDirectory.appendingPathComponent("control.sock").path
    }

    /// The same folder the app uses, worked out without the app.
    public static var defaultSocket: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".swiftsshvpn", isDirectory: true)
        return socket(supportDirectory: base.appendingPathComponent("SwiftSshVPN", isDirectory: true))
    }
}

/// A state the tool waits for, by asking for `status` again and again.
public enum ControlWaitTarget: Equatable, Sendable {
    /// Connected; to the named profile, if one is given.
    case connected(profile: String?)
    case disconnected
    /// The transfer has ended.
    case transferEnded
}

public enum ControlWaitOutcome: Equatable, Sendable {
    case reached
    case keepWaiting
    /// It cannot be reached any more, for the reason given.
    case failed(String)
}

public enum ControlWait {
    public static func outcome(_ target: ControlWaitTarget, _ status: ControlStatus) -> ControlWaitOutcome {
        switch target {
        case .connected(let profile):
            if status.state == "error" { return .failed(status.detail) }
            guard status.state == "connected" else { return .keepWaiting }
            guard let profile else { return .reached }
            return status.profile?.lowercased() == profile.lowercased() ? .reached : .keepWaiting
        case .disconnected:
            return status.state == "disconnected" || status.state == "error" ? .reached : .keepWaiting
        case .transferEnded:
            guard let transfer = status.transfer else { return .reached }
            switch transfer.state {
            case "running": return .keepWaiting
            case "interrupted", "stopped": return .failed(transfer.detail ?? transfer.state)
            case "finished" where transfer.filesFailed > 0:
                return .failed("\(transfer.filesFailed) file(s) not copied; the app's log names them")
            default: return .reached
            }
        }
    }
}

/// One run of the tool, worked out from its arguments.
public struct ControlInvocation: Equatable, Sendable {
    /// Nil for `wait`, which only asks for the status.
    public var request: ControlRequest?
    public var wait: ControlWaitTarget?
    public var waitSeconds: Double
    public var json: Bool

    public init(request: ControlRequest?, wait: ControlWaitTarget? = nil, waitSeconds: Double = 0, json: Bool = false) {
        self.request = request
        self.wait = wait
        self.waitSeconds = waitSeconds
        self.json = json
    }
}

public struct ControlUsageError: Error, Equatable, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum ControlArguments {
    public static let usage = """
    Usage: swiftsshvpnctl [--json] <command> [options]

      status                          the VPN's state, and the file transfer's if there is one
      profiles                        the profiles, * marks the one in use
      connect <profile> [--wait S]    connect. Between two Full VPN profiles it switches VPS without
                                      traffic leaving the VPN; otherwise it disconnects first.
                                      Refused for profiles set to SSH and files only.
                                      With --wait, wait until connected or S seconds have passed
      disconnect [--wait S]           disconnect
      bundle <file>                   write a support bundle
      log [N]                         the last N lines of the app's log (default 50)
      upload <file or folder>... --to <folder on the VPS> [options]
      download <path on the VPS>... --to <folder on this Mac> [options]
                                      transfer options: --profile <name> (default: the one in use),
                                      --existing skip|replace|keep-both (default skip), --wait S
      wait connected|disconnected|transfer [--profile <name>] [--timeout S]
      export <file> [<profile>...]    write the profiles (all, or the ones named) and their
                                      servers' host keys to a file; no passwords or key files
      import <file or folder> [--existing skip|replace|keep-both]
                                      add the profiles in an export file, or in every export file
                                      in a folder; a profile with the same name is skipped by default

    Paths on the VPS are relative to its home folder; ~/ is accepted. Turn the tool on in the
    app first: Preferences > Allow command-line control.

    Exit status: 0 done, 1 the app refused or the state cannot be reached, 2 wrong arguments,
    3 the app is not running or the tool is off, 4 waited too long.
    """

    /// `currentDirectory` makes paths on this Mac absolute; the app does not share it.
    public static func parse(_ arguments: [String], currentDirectory: String) throws -> ControlInvocation {
        var words = arguments
        var json = false
        words.removeAll { word in
            if word == "--json" { json = true; return true }
            return false
        }
        guard let commandWord = words.first else { throw ControlUsageError("No command given.") }
        var rest = Array(words.dropFirst())

        func option(_ name: String) throws -> String? {
            guard let index = rest.firstIndex(of: name) else { return nil }
            guard index + 1 < rest.count else { throw ControlUsageError("\(name) needs a value.") }
            let value = rest[index + 1]
            rest.removeSubrange(index...(index + 1))
            return value
        }
        func seconds(_ name: String) throws -> Double {
            guard let text = try option(name) else { return 0 }
            guard let value = Double(text), value >= 0 else { throw ControlUsageError("\(name) needs a number of seconds.") }
            return value
        }
        func noMore() throws {
            if let extra = rest.first { throw ControlUsageError("Unexpected argument: \(extra)") }
        }
        func local(_ path: String) -> String {
            let expanded = (path as NSString).expandingTildeInPath
            let absolute = expanded.hasPrefix("/") ? expanded : (currentDirectory as NSString).appendingPathComponent(expanded)
            return (absolute as NSString).standardizingPath
        }

        switch commandWord {
        case "status", "profiles":
            try noMore()
            return ControlInvocation(request: ControlRequest(command: ControlCommand(rawValue: commandWord)!), json: json)
        case "connect":
            let wait = try seconds("--wait")
            guard rest.count == 1 else { throw ControlUsageError("connect needs one profile name; quote names with spaces.") }
            let name = rest[0]
            return ControlInvocation(
                request: ControlRequest(command: .connect, profile: name),
                wait: wait > 0 ? .connected(profile: name) : nil,
                waitSeconds: wait,
                json: json
            )
        case "disconnect":
            let wait = try seconds("--wait")
            try noMore()
            return ControlInvocation(
                request: ControlRequest(command: .disconnect),
                wait: wait > 0 ? .disconnected : nil,
                waitSeconds: wait,
                json: json
            )
        case "bundle":
            guard rest.count == 1 else { throw ControlUsageError("bundle needs one file name.") }
            return ControlInvocation(request: ControlRequest(command: .bundle, paths: [local(rest[0])]), json: json)
        case "log":
            var count = 50
            if let first = rest.first {
                guard let value = Int(first), value > 0 else { throw ControlUsageError("log takes a number of lines.") }
                count = value
                rest.removeFirst()
            }
            try noMore()
            return ControlInvocation(request: ControlRequest(command: .log, count: count), json: json)
        case "upload", "download":
            let direction = ControlCommand(rawValue: commandWord)!
            guard let destination = try option("--to") else { throw ControlUsageError("\(commandWord) needs --to <folder>.") }
            let profile = try option("--profile")
            var existing = ControlExisting.skip
            if let text = try option("--existing") {
                guard let value = ControlExisting(rawValue: text) else {
                    throw ControlUsageError("--existing takes skip, replace or keep-both.")
                }
                existing = value
            }
            let wait = try seconds("--wait")
            if let flag = rest.first(where: { $0.hasPrefix("--") }) { throw ControlUsageError("Unknown option: \(flag)") }
            guard !rest.isEmpty else { throw ControlUsageError("\(commandWord) needs something to copy.") }
            let upload = direction == .upload
            return ControlInvocation(
                request: ControlRequest(
                    command: direction,
                    profile: profile,
                    paths: rest.map { upload ? local($0) : remote($0) },
                    destination: upload ? remote(destination) : local(destination),
                    existing: existing
                ),
                wait: wait > 0 ? .transferEnded : nil,
                waitSeconds: wait,
                json: json
            )
        case "wait":
            let profile = try option("--profile")
            let timeout = try seconds("--timeout")
            guard rest.count == 1 else { throw ControlUsageError("wait needs connected, disconnected or transfer.") }
            let target: ControlWaitTarget
            switch rest[0] {
            case "connected": target = .connected(profile: profile)
            case "disconnected": target = .disconnected
            case "transfer": target = .transferEnded
            default: throw ControlUsageError("wait needs connected, disconnected or transfer.")
            }
            return ControlInvocation(request: nil, wait: target, waitSeconds: timeout > 0 ? timeout : 60, json: json)
        case "export":
            guard let file = rest.first else { throw ControlUsageError("export needs a file name.") }
            if let flag = rest.first(where: { $0.hasPrefix("--") }) { throw ControlUsageError("Unknown option: \(flag)") }
            let names = Array(rest.dropFirst())
            return ControlInvocation(
                request: ControlRequest(command: .exportProfiles, paths: [local(file)], names: names.isEmpty ? nil : names),
                json: json
            )
        case "import":
            var existing = ControlExisting.skip
            if let text = try option("--existing") {
                guard let value = ControlExisting(rawValue: text) else {
                    throw ControlUsageError("--existing takes skip, replace or keep-both.")
                }
                existing = value
            }
            if let flag = rest.first(where: { $0.hasPrefix("--") }) { throw ControlUsageError("Unknown option: \(flag)") }
            guard rest.count == 1 else { throw ControlUsageError("import needs one file or folder.") }
            return ControlInvocation(
                request: ControlRequest(command: .importProfiles, paths: [local(rest[0])], existing: existing),
                json: json
            )
        case "help", "--help", "-h":
            throw ControlUsageError("")
        default:
            throw ControlUsageError("Unknown command: \(commandWord)")
        }
    }

    /// The server's SFTP paths are relative to the home folder; `~` and `~/x` mean the same.
    public static func remote(_ path: String) -> String {
        if path == "~" || path == "~/" { return "." }
        if path.hasPrefix("~/") { return String(path.dropFirst(2)) }
        return path
    }
}
