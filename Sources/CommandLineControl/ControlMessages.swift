import Foundation

/// What `swiftsshvpnctl` can ask the app. Each is one request and one answer; waiting for a
/// state is done by the tool, by asking for `status` again.
public enum ControlCommand: String, Codable, Sendable, CaseIterable {
    case status
    case profiles
    case connect
    case disconnect
    case bundle
    case log
    case upload
    case download
    /// Write the profiles, or the named ones, to `paths[0]`.
    case exportProfiles = "export"
    /// Add the profiles in the file `paths[0]`.
    case importProfiles = "import"
}

/// What to do with a file whose name is already used at the destination.
public enum ControlExisting: String, Codable, Sendable, CaseIterable {
    case skip
    case replace
    case keepBoth = "keep-both"
}

public struct ControlRequest: Codable, Equatable, Sendable {
    public var command: ControlCommand
    /// A profile's name, for `connect`, `upload` and `download`.
    public var profile: String?
    /// For `bundle`: the file to write. For transfers: what to copy.
    public var paths: [String]?
    /// For transfers: the folder to copy into.
    public var destination: String?
    public var existing: ControlExisting?
    /// For `log`: how many lines.
    public var count: Int?
    /// For `export`: the profiles to write; all when nil.
    public var names: [String]?

    public init(
        command: ControlCommand,
        profile: String? = nil,
        paths: [String]? = nil,
        destination: String? = nil,
        existing: ControlExisting? = nil,
        count: Int? = nil,
        names: [String]? = nil
    ) {
        self.command = command
        self.profile = profile
        self.paths = paths
        self.destination = destination
        self.existing = existing
        self.count = count
        self.names = names
    }
}

public struct ControlTransfer: Codable, Equatable, Sendable {
    /// idle, running, interrupted, finished or stopped.
    public var state: String
    public var direction: String?
    public var filesDone: Int
    public var filesTotal: Int
    public var bytesDone: UInt64
    public var bytesTotal: UInt64
    /// Bytes sent over the network, counting any sent again after a reconnect. Missing from
    /// apps built before it was added.
    public var bytesMoved: UInt64?
    /// Files a finished transfer could not copy.
    public var filesFailed: Int
    /// The result, or why it stopped.
    public var detail: String?

    public init(
        state: String,
        direction: String? = nil,
        filesDone: Int = 0,
        filesTotal: Int = 0,
        bytesDone: UInt64 = 0,
        bytesTotal: UInt64 = 0,
        bytesMoved: UInt64? = nil,
        filesFailed: Int = 0,
        detail: String? = nil
    ) {
        self.state = state
        self.direction = direction
        self.filesDone = filesDone
        self.filesTotal = filesTotal
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.bytesMoved = bytesMoved
        self.filesFailed = filesFailed
        self.detail = detail
    }
}

public struct ControlStatus: Codable, Equatable, Sendable {
    /// disconnected, connecting, reconnecting, connected or error.
    public var state: String
    /// The status line the app shows.
    public var detail: String
    /// The profile in use, while one is.
    public var profile: String?
    public var remoteIP: String?
    public var interface: String?
    /// A failover keeps the tunnel up, with traffic blocked, until the next VPS is connected.
    public var holdingTunnel: Bool
    public var build: String
    public var transfer: ControlTransfer?

    public init(
        state: String,
        detail: String,
        profile: String? = nil,
        remoteIP: String? = nil,
        interface: String? = nil,
        holdingTunnel: Bool = false,
        build: String,
        transfer: ControlTransfer? = nil
    ) {
        self.state = state
        self.detail = detail
        self.profile = profile
        self.remoteIP = remoteIP
        self.interface = interface
        self.holdingTunnel = holdingTunnel
        self.build = build
        self.transfer = transfer
    }
}

public struct ControlProfile: Codable, Equatable, Sendable {
    public var name: String
    public var host: String
    public var mode: String
    public var selected: Bool
    public var active: Bool

    public init(name: String, host: String, mode: String, selected: Bool, active: Bool) {
        self.name = name
        self.host = host
        self.mode = mode
        self.selected = selected
        self.active = active
    }
}

public struct ControlResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var message: String?
    public var status: ControlStatus?
    public var profiles: [ControlProfile]?
    public var lines: [String]?

    public init(
        ok: Bool,
        message: String? = nil,
        status: ControlStatus? = nil,
        profiles: [ControlProfile]? = nil,
        lines: [String]? = nil
    ) {
        self.ok = ok
        self.message = message
        self.status = status
        self.profiles = profiles
        self.lines = lines
    }

    public static func failure(_ message: String) -> ControlResponse {
        ControlResponse(ok: false, message: message)
    }
}

/// Requests and answers travel as one line of JSON each.
public enum ControlCoding {
    /// Larger requests are refused; the largest real one is a list of paths.
    public static let maxLineBytes = 1 << 20

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value) + Data([UInt8(ascii: "\n")])
    }

    public static func decode<T: Decodable>(_ type: T.Type, from line: Data) throws -> T {
        try JSONDecoder().decode(type, from: line)
    }
}
