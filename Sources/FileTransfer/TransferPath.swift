import Foundation

/// A file path on this Mac or on the server, kept as the bytes the file system uses.
///
/// Linux file names are bytes and need not be valid UTF-8, and Swift strings treat differently
/// composed Unicode names as equal. Keeping bytes means a name that came from a listing is sent
/// back exactly as it was.
public struct TransferPath: Hashable, Sendable {
    public let bytes: [UInt8]

    public init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    public init(_ string: String) {
        self.bytes = Array(string.utf8)
    }

    /// The path as text, for display. Bytes that are not UTF-8 show as replacement characters.
    public var display: String {
        String(decoding: bytes, as: UTF8.self)
    }

    /// The last component, without trailing slashes. Empty for `/`.
    public var name: [UInt8] {
        let trimmed = trimmedBytes
        guard let slash = trimmed.lastIndex(of: Self.slash) else { return trimmed }
        return Array(trimmed[(slash + 1)...])
    }

    /// The folder that holds this path. `/` is its own parent.
    public var parent: TransferPath {
        let trimmed = trimmedBytes
        guard let slash = trimmed.lastIndex(of: Self.slash) else { return TransferPath(".") }
        return slash == 0 ? TransferPath("/") : TransferPath(bytes: Array(trimmed[..<slash]))
    }

    public func appending(_ name: [UInt8]) -> TransferPath {
        if bytes.last == Self.slash { return TransferPath(bytes: bytes + name) }
        return TransferPath(bytes: bytes + [Self.slash] + name)
    }

    public func appending(_ name: String) -> TransferPath {
        appending(Array(name.utf8))
    }

    /// Whether a name from a directory listing is a plain name. A server that answers with
    /// `../x` or `a/b` could otherwise make a download write outside the chosen folder.
    static func isSafeName(_ name: [UInt8]) -> Bool {
        !name.isEmpty
            && name != [UInt8(ascii: ".")]
            && name != [UInt8(ascii: "."), UInt8(ascii: ".")]
            && !name.contains(slash)
            && !name.contains(0)
    }

    func withCPath<R>(_ body: (UnsafePointer<CChar>) throws -> R) rethrows -> R {
        let terminated = bytes.map { CChar(bitPattern: $0) } + [0]
        return try terminated.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }

    private static let slash = UInt8(ascii: "/")

    private var trimmedBytes: [UInt8] {
        var result = bytes
        while result.count > 1, result.last == Self.slash { result.removeLast() }
        return result
    }
}

public enum FileKind: Sendable, Equatable {
    case file
    case directory
    case symlink
    /// A device, socket or named pipe. Opening one can block or have side effects.
    case other

    init(mode: UInt32) {
        switch mode & 0o170000 {
        case 0o100000: self = .file
        case 0o040000: self = .directory
        case 0o120000: self = .symlink
        default: self = .other
        }
    }
}

public struct FileInfo: Sendable, Equatable {
    public var kind: FileKind
    public var size: UInt64
    /// Seconds since 1970. SFTP version 3 carries no finer time.
    public var modified: UInt32
    /// The permission bits only, without the file type.
    public var permissions: UInt32

    public init(kind: FileKind, size: UInt64, modified: UInt32, permissions: UInt32) {
        self.kind = kind
        self.size = size
        self.modified = modified
        self.permissions = permissions
    }
}

public struct DirectoryEntry: Sendable, Equatable {
    public let name: [UInt8]
    public let info: FileInfo
    /// What a symbolic link points to. Nil for a broken link and for anything that is not a link.
    public let target: FileInfo?

    public init(name: [UInt8], info: FileInfo, target: FileInfo? = nil) {
        self.name = name
        self.info = info
        self.target = target
    }

    public var displayName: String { String(decoding: name, as: UTF8.self) }

    /// The file or folder a user means by this entry: a link's target, otherwise the entry.
    public var resolved: FileInfo? { info.kind == .symlink ? target : info }
}
