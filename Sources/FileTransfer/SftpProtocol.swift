import Foundation

/// SFTP version 3, the version OpenSSH speaks (draft-ietf-secsh-filexfer-02).
enum SftpType {
    static let initialize: UInt8 = 1
    static let version: UInt8 = 2
    static let open: UInt8 = 3
    static let close: UInt8 = 4
    static let read: UInt8 = 5
    static let write: UInt8 = 6
    static let lstat: UInt8 = 7
    static let fstat: UInt8 = 8
    static let fsetstat: UInt8 = 10
    static let opendir: UInt8 = 11
    static let readdir: UInt8 = 12
    static let remove: UInt8 = 13
    static let mkdir: UInt8 = 14
    static let realpath: UInt8 = 16
    static let stat: UInt8 = 17
    static let rename: UInt8 = 18
    static let status: UInt8 = 101
    static let handle: UInt8 = 102
    static let data: UInt8 = 103
    static let name: UInt8 = 104
    static let attrs: UInt8 = 105
    static let extended: UInt8 = 200
}

enum SftpOpenFlags {
    static let read: UInt32 = 0x01
    static let write: UInt32 = 0x02
    static let create: UInt32 = 0x08
    static let truncate: UInt32 = 0x10
    static let exclusive: UInt32 = 0x20
}

public enum SftpStatusCode {
    public static let ok: UInt32 = 0
    public static let endOfFile: UInt32 = 1
    public static let noSuchFile: UInt32 = 2
    public static let permissionDenied: UInt32 = 3
    public static let failure: UInt32 = 4
}

public enum SftpError: Error, Equatable, LocalizedError {
    /// The connection ended. The text says why, when ssh gave a reason.
    case connectionLost(String?)
    /// ssh could not log in or start SFTP, and trying again would end the same way.
    case rejected(String)
    /// The server answered a request with an error.
    case status(code: UInt32, message: String)
    case protocolViolation(String)

    public var errorDescription: String? {
        switch self {
        case .connectionLost(let reason):
            return reason.map { "The connection was lost: \($0)" } ?? "The connection was lost."
        case .rejected(let reason):
            return reason
        case .status(let code, let message):
            switch code {
            case SftpStatusCode.noSuchFile: return "No such file or folder on the server."
            case SftpStatusCode.permissionDenied: return "The server denied permission."
            default: return message.isEmpty ? "The server reported error \(code)." : "The server reported: \(message)"
            }
        case .protocolViolation(let detail):
            return "Unexpected answer from the server: \(detail)"
        }
    }

    var isConnectionLost: Bool {
        if case .connectionLost = self { return true }
        return false
    }

    /// The Mac's own network was changing: it had no address or route yet. Worth trying again
    /// even when the job has never connected, unlike a wrong host or a server that is down.
    /// Rounds 28 and 28b: an upload started a few seconds after a Wi-Fi change stopped at once
    /// with "Can't assign requested address".
    var isLocalNetworkChanging: Bool {
        guard case .connectionLost(let reason?) = self else { return false }
        let signs = [
            "Can't assign requested address", "Network is unreachable", "Network is down",
            "No route to host", "Could not resolve hostname", "nodename nor servname",
            "Temporary failure in name resolution",
        ]
        return signs.contains { reason.contains($0) }
    }
}

struct SftpWriter {
    private(set) var bytes: [UInt8] = []

    mutating func u8(_ value: UInt8) { bytes.append(value) }

    mutating func u32(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
        }
    }

    mutating func u64(_ value: UInt64) {
        u32(UInt32(truncatingIfNeeded: value >> 32))
        u32(UInt32(truncatingIfNeeded: value))
    }

    mutating func string(_ value: [UInt8]) {
        u32(UInt32(value.count))
        bytes.append(contentsOf: value)
    }

    mutating func string(_ value: String) { string(Array(value.utf8)) }

    mutating func attributes(permissions: UInt32? = nil, modified: UInt32? = nil) {
        var flags: UInt32 = 0
        if permissions != nil { flags |= SftpAttributeFlags.permissions }
        if modified != nil { flags |= SftpAttributeFlags.times }
        u32(flags)
        if let permissions { u32(permissions) }
        if let modified {
            u32(modified) // access time
            u32(modified)
        }
    }
}

enum SftpAttributeFlags {
    static let size: UInt32 = 0x01
    static let owner: UInt32 = 0x02
    static let permissions: UInt32 = 0x04
    static let times: UInt32 = 0x08
    static let extended: UInt32 = 0x8000_0000
}

struct SftpReader {
    private let bytes: [UInt8]
    private var position = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var isAtEnd: Bool { position >= bytes.count }

    mutating func u8() throws -> UInt8 {
        guard position < bytes.count else { throw SftpError.protocolViolation("short packet") }
        defer { position += 1 }
        return bytes[position]
    }

    mutating func u32() throws -> UInt32 {
        guard bytes.count - position >= 4 else { throw SftpError.protocolViolation("short packet") }
        defer { position += 4 }
        return bytes[position..<(position + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func u64() throws -> UInt64 {
        let high = try u32()
        let low = try u32()
        return UInt64(high) << 32 | UInt64(low)
    }

    mutating func string() throws -> [UInt8] {
        let count = Int(try u32())
        guard bytes.count - position >= count else { throw SftpError.protocolViolation("short packet") }
        defer { position += count }
        return Array(bytes[position..<(position + count)])
    }

    mutating func attributes() throws -> FileInfo {
        let flags = try u32()
        let size = flags & SftpAttributeFlags.size != 0 ? try u64() : 0
        if flags & SftpAttributeFlags.owner != 0 {
            _ = try u32()
            _ = try u32()
        }
        // A server that leaves the mode out gives no file type either; treat it as a file.
        let mode = flags & SftpAttributeFlags.permissions != 0 ? try u32() : 0o100644
        var modified: UInt32 = 0
        if flags & SftpAttributeFlags.times != 0 {
            _ = try u32()
            modified = try u32()
        }
        if flags & SftpAttributeFlags.extended != 0 {
            for _ in 0..<(try u32()) {
                _ = try string()
                _ = try string()
            }
        }
        return FileInfo(kind: FileKind(mode: mode), size: size, modified: modified, permissions: mode & 0o7777)
    }
}
