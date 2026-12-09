import Foundation

/// A read that has been asked for. `wait` returns the bytes, which may be fewer than asked for,
/// or an empty array at the end of the file.
struct PendingRead: Sendable {
    let offset: UInt64
    let count: Int
    let wait: @Sendable () async throws -> [UInt8]
}

struct PendingWrite: Sendable {
    let count: Int
    let isReady: @Sendable () -> Bool
    let wait: @Sendable () async throws -> Void
}

protocol OpenFile: Sendable {
    func read(at offset: UInt64, count: Int) -> PendingRead
    func write(_ bytes: [UInt8], at offset: UInt64) -> PendingWrite
    /// Sets the final permissions and modification time.
    func setAttributes(permissions: UInt32, modified: UInt32) async throws
    func close() async throws
    /// Sets the final permissions and time if the file system can, then closes the file. Throws
    /// only when the file could not be closed, or the job must stop.
    func close(settingPermissions permissions: UInt32, modified: UInt32) async throws
}

/// The file operations a transfer needs, the same for this Mac and for the server.
public protocol FileSide: Sendable {
    /// The entries of a folder, without `.` and `..`, with links resolved.
    func list(_ directory: TransferPath) async throws -> [DirectoryEntry]
    /// Nil when nothing is there.
    func info(_ path: TransferPath, followLinks: Bool) async throws -> FileInfo?
    func realPath(_ path: TransferPath) async throws -> TransferPath
}

protocol WritableFileSide: FileSide {
    /// Whether `directory` treats `A` and `a` as the same name.
    func ignoresCase(in directory: TransferPath) -> Bool
    /// A source name as it should be stored on this side.
    func storedName(_ name: [UInt8]) -> [UInt8]
    func makeDirectory(_ path: TransferPath, permissions: UInt32) async throws
    func remove(_ path: TransferPath) async throws
    /// Moves a finished file to its final name. Without `replacing`, fails if the name is taken.
    func move(_ path: TransferPath, to destination: TransferPath, replacing: Bool) async throws
    func openForReading(_ path: TransferPath) async throws -> any OpenFile
    /// Opens a partial file. With `resuming` it must exist and keeps its contents; otherwise it
    /// is created, readable by its owner only.
    func openForWriting(_ path: TransferPath, resuming: Bool) async throws -> any OpenFile
}

// MARK: - This Mac

public struct LocalFileError: Error, Equatable, LocalizedError {
    public let code: Int32
    public init(code: Int32) { self.code = code }
    public var errorDescription: String? {
        switch code {
        case EEXIST: return "Something with this name already exists on this Mac."
        case EPERM: return "macOS did not allow access. Check System Settings > Privacy & Security > Files and Folders."
        case ENOSPC: return "This Mac's disk is full."
        default: return String(cString: strerror(code)) + "."
        }
    }
}

public struct LocalFiles: WritableFileSide {
    public init() {}

    public func list(_ directory: TransferPath) async throws -> [DirectoryEntry] {
        guard let stream = directory.withCPath({ opendir($0) }) else { throw LocalFileError(code: errno) }
        defer { closedir(stream) }
        var entries: [DirectoryEntry] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw LocalFileError(code: errno) }
                break
            }
            let name = withUnsafePointer(to: &item.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: UInt8.self, capacity: MemoryLayout.size(ofValue: pointer.pointee)) {
                    Array(UnsafeBufferPointer(start: $0, count: strlen(UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))))
                }
            }
            guard TransferPath.isSafeName(name) else { continue }
            let path = directory.appending(name)
            // Gone since it was listed, or not readable: leave it out rather than fail the folder.
            guard let info = try? Self.status(path, followLinks: false) else { continue }
            let target = info.kind == .symlink ? try? Self.status(path, followLinks: true) : nil
            entries.append(DirectoryEntry(name: name, info: info, target: target))
        }
        return entries
    }

    public func info(_ path: TransferPath, followLinks: Bool) async throws -> FileInfo? {
        do {
            return try Self.status(path, followLinks: followLinks)
        } catch let error as LocalFileError where error.code == ENOENT || error.code == ENOTDIR {
            return nil
        }
    }

    public func realPath(_ path: TransferPath) async throws -> TransferPath {
        guard let resolved = path.withCPath({ realpath($0, nil) }) else { throw LocalFileError(code: errno) }
        defer { free(resolved) }
        return TransferPath(bytes: UnsafeBufferPointer(start: resolved, count: strlen(resolved)).map { UInt8(bitPattern: $0) })
    }

    func ignoresCase(in directory: TransferPath) -> Bool {
        #if canImport(Darwin)
        let url = URL(fileURLWithPath: directory.display)
        let values = try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        return values?.volumeSupportsCaseSensitiveNames != true
        #else
        return false
        #endif
    }

    /// macOS only accepts names that are valid UTF-8.
    func storedName(_ name: [UInt8]) -> [UInt8] {
        Array(String(decoding: name, as: UTF8.self).utf8)
    }

    func makeDirectory(_ path: TransferPath, permissions: UInt32) async throws {
        try Self.check(path.withCPath { mkdir($0, mode_t(permissions)) })
    }

    func remove(_ path: TransferPath) async throws {
        try Self.check(path.withCPath { unlink($0) })
    }

    func move(_ path: TransferPath, to destination: TransferPath, replacing: Bool) async throws {
        try path.withCPath { from in
            try destination.withCPath { to in
                if !replacing {
                    #if canImport(Darwin)
                    if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return }
                    guard errno == ENOTSUP || errno == EINVAL else { throw LocalFileError(code: errno) }
                    #endif
                    // The volume cannot do it in one step, so look first.
                    var existing = stat()
                    if lstat(to, &existing) == 0 { throw LocalFileError(code: EEXIST) }
                }
                try Self.check(rename(from, to))
            }
        }
    }

    func openForReading(_ path: TransferPath) async throws -> any OpenFile {
        try LocalFile(path, flags: O_RDONLY | O_CLOEXEC)
    }

    func openForWriting(_ path: TransferPath, resuming: Bool) async throws -> any OpenFile {
        let flags = O_WRONLY | O_CLOEXEC | O_NOFOLLOW
        return try LocalFile(path, flags: resuming ? flags : flags | O_CREAT | O_EXCL)
    }

    static func check(_ result: Int32) throws {
        if result != 0 { throw LocalFileError(code: errno) }
    }

    private static func status(_ path: TransferPath, followLinks: Bool) throws -> FileInfo {
        var value = stat()
        try check(path.withCPath { followLinks ? stat($0, &value) : lstat($0, &value) })
        #if canImport(Darwin)
        let seconds = value.st_mtimespec.tv_sec
        #else
        let seconds = value.st_mtim.tv_sec
        #endif
        return FileInfo(
            kind: FileKind(mode: UInt32(value.st_mode)),
            size: UInt64(max(0, value.st_size)),
            modified: UInt32(clamping: seconds),
            permissions: UInt32(value.st_mode) & 0o7777
        )
    }
}

private final class LocalFile: OpenFile, @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32

    init(_ path: TransferPath, flags: Int32) throws {
        fd = path.withCPath { open($0, flags, 0o600) }
        if fd < 0 { throw LocalFileError(code: errno) }
    }

    deinit {
        if fd >= 0 { _ = Foundation.close(fd) }
    }

    func read(at offset: UInt64, count: Int) -> PendingRead {
        let result = Result<[UInt8], Error> {
            var bytes = [UInt8](repeating: 0, count: count)
            var got: Int
            repeat {
                got = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, count, off_t(offset)) }
            } while got < 0 && errno == EINTR
            if got < 0 { throw LocalFileError(code: errno) }
            return got == count ? bytes : Array(bytes[..<got])
        }
        return PendingRead(offset: offset, count: count) { try result.get() }
    }

    func write(_ bytes: [UInt8], at offset: UInt64) -> PendingWrite {
        let result = Result<Void, Error> {
            try bytes.withUnsafeBytes { buffer in
                var done = 0
                while done < buffer.count {
                    let written = pwrite(fd, buffer.baseAddress! + done, buffer.count - done, off_t(offset) + off_t(done))
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw LocalFileError(code: errno)
                    }
                    done += written
                }
            }
        }
        return PendingWrite(count: bytes.count, isReady: { true }, wait: { try result.get() })
    }

    func setAttributes(permissions: UInt32, modified: UInt32) async throws {
        try LocalFiles.check(fchmod(fd, mode_t(permissions)))
        let time = timespec(tv_sec: Int(modified), tv_nsec: 0)
        try LocalFiles.check([time, time].withUnsafeBufferPointer { futimens(fd, $0.baseAddress!) })
    }

    func close(settingPermissions permissions: UInt32, modified: UInt32) async throws {
        try? await setAttributes(permissions: permissions, modified: modified)
        try await close()
    }

    func close() async throws {
        let closing: Int32 = lock.withLock {
            defer { fd = -1 }
            return fd
        }
        if closing >= 0 { try LocalFiles.check(Foundation.close(closing)) }
    }
}

// MARK: - The server

public struct RemoteFiles: WritableFileSide {
    let connection: SftpConnection

    init(_ connection: SftpConnection) { self.connection = connection }

    public func list(_ directory: TransferPath) async throws -> [DirectoryEntry] {
        let entries = try await connection.listDirectory(directory)
        // Ask about all links at once; one at a time would cost a round trip each.
        let targets = entries.map { entry in
            entry.info.kind == .symlink ? connection.info(directory.appending(entry.name), followLinks: true) : nil
        }
        var result: [DirectoryEntry] = []
        result.reserveCapacity(entries.count)
        for (entry, reply) in zip(entries, targets) {
            guard let reply else {
                result.append(entry)
                continue
            }
            do {
                result.append(DirectoryEntry(name: entry.name, info: entry.info, target: try await reply.fileInfo()))
            } catch SftpError.status {
                result.append(entry) // a broken link
            }
        }
        return result
    }

    public func info(_ path: TransferPath, followLinks: Bool) async throws -> FileInfo? {
        do {
            return try await connection.info(path, followLinks: followLinks).fileInfo()
        } catch SftpError.status(SftpStatusCode.noSuchFile, _) {
            return nil
        }
    }

    public func realPath(_ path: TransferPath) async throws -> TransferPath {
        try await connection.realPath(path)
    }

    func ignoresCase(in directory: TransferPath) -> Bool { false }

    /// Some Mac names store `é` as `e` plus an accent. Linux tools expect the single character.
    func storedName(_ name: [UInt8]) -> [UInt8] {
        guard let text = String(bytes: name, encoding: .utf8) else { return name }
        return Array(text.precomposedStringWithCanonicalMapping.utf8)
    }

    func makeDirectory(_ path: TransferPath, permissions: UInt32) async throws {
        try await connection.send(SftpType.mkdir) {
            $0.string(path.bytes)
            $0.attributes(permissions: permissions)
        }.done()
    }

    func remove(_ path: TransferPath) async throws {
        try await connection.send(SftpType.remove) { $0.string(path.bytes) }.done()
    }

    func move(_ path: TransferPath, to destination: TransferPath, replacing: Bool) async throws {
        if replacing, connection.hasPosixRename {
            try await connection.send(SftpType.extended) {
                $0.string("posix-rename@openssh.com")
                $0.string(path.bytes)
                $0.string(destination.bytes)
            }.done()
            return
        }
        // Version 3's own rename fails when the name is taken.
        if replacing, try await info(destination, followLinks: false) != nil {
            try await remove(destination)
        }
        try await connection.send(SftpType.rename) {
            $0.string(path.bytes)
            $0.string(destination.bytes)
        }.done()
    }

    func openForReading(_ path: TransferPath) async throws -> any OpenFile {
        RemoteFile(connection, handle: try await connection.open(path, flags: SftpOpenFlags.read))
    }

    func openForWriting(_ path: TransferPath, resuming: Bool) async throws -> any OpenFile {
        let flags = resuming
            ? SftpOpenFlags.write
            : SftpOpenFlags.write | SftpOpenFlags.create | SftpOpenFlags.exclusive
        return RemoteFile(connection, handle: try await connection.open(path, flags: flags, permissions: 0o600))
    }
}

private final class RemoteFile: OpenFile, @unchecked Sendable {
    private let connection: SftpConnection
    private let handle: [UInt8]
    private let lock = NSLock()
    private var isClosed = false

    init(_ connection: SftpConnection, handle: [UInt8]) {
        self.connection = connection
        self.handle = handle
    }

    deinit {
        if !isClosed { _ = connection.closeHandle(handle) }
    }

    func read(at offset: UInt64, count: Int) -> PendingRead {
        let reply = connection.send(SftpType.read) {
            $0.string(handle)
            $0.u64(offset)
            $0.u32(UInt32(count))
        }
        return PendingRead(offset: offset, count: count) {
            let bytes = try await reply.data() ?? []
            guard bytes.count <= count else { throw SftpError.protocolViolation("more data than asked for") }
            return bytes
        }
    }

    func write(_ bytes: [UInt8], at offset: UInt64) -> PendingWrite {
        let reply = connection.send(SftpType.write) {
            $0.string(handle)
            $0.u64(offset)
            $0.string(bytes)
        }
        return PendingWrite(count: bytes.count, isReady: { reply.isReady }, wait: {
            do {
                try await reply.done()
            } catch SftpError.status(SftpStatusCode.failure, _) {
                throw SftpError.status(code: SftpStatusCode.failure, message: "could not write the file; the server's disk may be full")
            }
        })
    }

    func setAttributes(permissions: UInt32, modified: UInt32) async throws {
        try await connection.send(SftpType.fsetstat) {
            $0.string(handle)
            $0.attributes(permissions: permissions, modified: modified)
        }.done()
    }

    func close() async throws {
        let alreadyClosed = lock.withLock {
            defer { isClosed = true }
            return isClosed
        }
        if !alreadyClosed { try await connection.closeHandle(handle).done() }
    }

    /// Both requests go out together, so this costs one round trip instead of two. The server
    /// handles them in order, so the time is set before the file is closed.
    func close(settingPermissions permissions: UInt32, modified: UInt32) async throws {
        let attributes = connection.send(SftpType.fsetstat) {
            $0.string(handle)
            $0.attributes(permissions: permissions, modified: modified)
        }
        let alreadyClosed = lock.withLock {
            defer { isClosed = true }
            return isClosed
        }
        let closing = alreadyClosed ? nil : connection.closeHandle(handle)
        do {
            try await attributes.done()
        } catch SftpError.status {
            // Not supported there; the contents are complete.
        }
        try await closing?.done()
    }
}
