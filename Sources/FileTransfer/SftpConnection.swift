import Foundation

/// One SFTP session over a pair of file descriptors, normally the pipes of an `ssh -s … sftp`
/// process.
///
/// Requests can overlap. `send` queues a request and returns at once, in call order, so a caller
/// can keep many reads or writes in flight and the round trip to the server does not limit speed.
public final class SftpConnection: @unchecked Sendable {
    /// OpenSSH's own limit for one SFTP packet.
    static let maxPacketBytes = 256 * 1024 + 1024

    private let readFD: Int32
    private let writeFD: Int32
    private let onClose: @Sendable () -> Void
    private let writeQueue = DispatchQueue(label: "SftpConnection.write")
    private let versionReply = SftpReply()

    private let lock = NSLock()
    private var pending: [UInt32: SftpReply] = [:]
    private var nextId: UInt32 = 1
    private var closeError: SftpError?
    private var extensions: [String: String] = [:]
    /// When the last packet arrived, in uptime nanoseconds.
    private var lastReceivedNs: UInt64 = 0

    /// Takes over both descriptors. `onClose` runs once, when the session ends for any reason;
    /// it must make the other side close its ends, for example by ending the ssh process.
    init(readFD: Int32, writeFD: Int32, onClose: @escaping @Sendable () -> Void) {
        self.readFD = readFD
        self.writeFD = writeFD
        self.onClose = onClose
        #if canImport(Darwin)
        // Writing after ssh has gone must fail with EPIPE, not end the app.
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
        #endif
        let thread = Thread { [self] in readLoop() }
        thread.name = "SftpConnection.read"
        thread.start()
    }

    public var isOpen: Bool { lock.withLock { closeError == nil } }

    var hasPosixRename: Bool { lock.withLock { extensions["posix-rename@openssh.com"] == "1" } }

    /// Exchanges protocol versions. Must finish before any other request.
    func handshake() async throws {
        var body = SftpWriter()
        body.u8(SftpType.initialize)
        body.u32(3)
        enqueue(body.bytes)
        var reader = SftpReader(try await versionReply.message().body)
        let version = try reader.u32()
        guard version >= 3 else {
            throw SftpError.rejected("The server only supports SFTP version \(version); version 3 is needed.")
        }
        var found: [String: String] = [:]
        while !reader.isAtEnd {
            let name = String(decoding: try reader.string(), as: UTF8.self)
            found[name] = String(decoding: try reader.string(), as: UTF8.self)
        }
        lock.withLock { extensions = found }
    }

    /// Ends the session. Every request without an answer fails with `connectionLost`.
    public func close() {
        finish(.connectionLost(nil))
    }

    /// Asks the server something and waits up to `seconds` for anything to arrive: that answer,
    /// or one to a request already in flight. Closes the session if nothing does, and returns
    /// whether something did. ssh only notices a dead path when its keepalive gives up.
    public func checkAlive(within seconds: TimeInterval) async -> Bool {
        let start = DispatchTime.now().uptimeNanoseconds
        let deadline = start + UInt64(max(0, seconds) * 1_000_000_000)
        _ = info(TransferPath("."), followLinks: false)
        while true {
            let (open, heard) = lock.withLock { (closeError == nil, lastReceivedNs > start) }
            if !open { return false }
            if heard { return true }
            if DispatchTime.now().uptimeNanoseconds >= deadline { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        finish(.connectionLost("no answer for \(Int(seconds)) s after the network changed"))
        return false
    }

    func send(_ type: UInt8, _ build: (inout SftpWriter) -> Void) -> SftpReply {
        let reply = SftpReply()
        var body = SftpWriter()
        build(&body)
        let failure: SftpError? = lock.withLock {
            if let closeError { return closeError }
            let id = nextId
            nextId &+= 1
            pending[id] = reply
            var header = SftpWriter()
            header.u8(type)
            header.u32(id)
            // Queued under the lock so requests go out in the order they were numbered.
            enqueue(header.bytes + body.bytes)
            return nil
        }
        if let failure { reply.complete(.failure(failure)) }
        return reply
    }

    // MARK: - Requests

    func open(_ path: TransferPath, flags: UInt32, permissions: UInt32? = nil) async throws -> [UInt8] {
        try await send(SftpType.open) {
            $0.string(path.bytes)
            $0.u32(flags)
            $0.attributes(permissions: permissions)
        }.handle()
    }

    func closeHandle(_ handle: [UInt8]) -> SftpReply {
        send(SftpType.close) { $0.string(handle) }
    }

    func info(_ path: TransferPath, followLinks: Bool) -> SftpReply {
        send(followLinks ? SftpType.stat : SftpType.lstat) { $0.string(path.bytes) }
    }

    func realPath(_ path: TransferPath) async throws -> TransferPath {
        let names = try await send(SftpType.realpath) { $0.string(path.bytes) }.names()
        guard let names, let first = names.first else {
            throw SftpError.protocolViolation("no path in the answer")
        }
        return TransferPath(bytes: first.name)
    }

    func listDirectory(_ path: TransferPath) async throws -> [DirectoryEntry] {
        let handle = try await send(SftpType.opendir) { $0.string(path.bytes) }.handle()
        defer { _ = closeHandle(handle) }
        var entries: [DirectoryEntry] = []
        var reachedEnd = false
        while !reachedEnd {
            try Task.checkCancellation()
            // A large folder takes many answers; asking for a few at a time saves round trips.
            let replies = (0..<4).map { _ in send(SftpType.readdir) { $0.string(handle) } }
            for reply in replies {
                guard let names = try await reply.names() else {
                    reachedEnd = true
                    continue
                }
                entries += names
            }
        }
        return entries.filter { TransferPath.isSafeName($0.name) }
    }

    // MARK: - Transport

    private func enqueue(_ packet: [UInt8]) {
        var framed = SftpWriter()
        framed.u32(UInt32(packet.count))
        let bytes = framed.bytes + packet
        writeQueue.async { [self] in
            guard isOpen else { return }
            if !Self.writeAll(writeFD, bytes) { finish(.connectionLost(nil)) }
        }
    }

    private static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    /// Reads exactly `count` bytes, or returns nil at the end of the stream.
    private static func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let got = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, count - offset) }
            if got < 0 && errno == EINTR { continue }
            if got <= 0 { return nil }
            offset += got
        }
        return bytes
    }

    private func readLoop() {
        var sawVersion = false
        var failure = SftpError.connectionLost(nil)
        while let header = Self.readExactly(readFD, 4) {
            let length = Int(header.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard length >= 1, length <= Self.maxPacketBytes else {
                failure = sawVersion
                    ? .protocolViolation("packet of \(length) bytes")
                    : .rejected("The server sent text before the file transfer started. A startup file such as .bashrc on the server probably prints something; it must print nothing for non-interactive logins.")
                break
            }
            guard let packet = Self.readExactly(readFD, length) else { break }
            let now = DispatchTime.now().uptimeNanoseconds
            lock.withLock { lastReceivedNs = now }
            let type = packet[0]
            if !sawVersion {
                guard type == SftpType.version else {
                    failure = .protocolViolation("first packet has type \(type)")
                    break
                }
                sawVersion = true
                versionReply.complete(.success(SftpMessage(type: type, body: Array(packet[1...]))))
                continue
            }
            guard length >= 5 else {
                failure = .protocolViolation("packet without a request number")
                break
            }
            let id = packet[1..<5].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let reply = lock.withLock { pending.removeValue(forKey: id) }
            reply?.complete(.success(SftpMessage(type: type, body: Array(packet[5...]))))
        }
        finish(failure)
        // Only this thread reads, so nothing can be using the descriptor now.
        Foundation.close(readFD)
    }

    private func finish(_ error: SftpError) {
        let replies: [SftpReply]? = lock.withLock {
            guard closeError == nil else { return nil }
            closeError = error.isConnectionLost ? error : .connectionLost(error.errorDescription)
            defer { pending = [:] }
            return Array(pending.values)
        }
        guard let replies else { return }
        onClose()
        writeQueue.async { [writeFD] in Foundation.close(writeFD) }
        versionReply.complete(.failure(error))
        for reply in replies { reply.complete(.failure(error)) }
    }
}

struct SftpMessage: Sendable {
    let type: UInt8
    let body: [UInt8]
}

/// The answer to one request. One caller may wait for it, before or after it arrives.
final class SftpReply: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<SftpMessage, Error>?
    private var waiter: CheckedContinuation<SftpMessage, Error>?

    var isReady: Bool { lock.withLock { result != nil } }

    func complete(_ value: Result<SftpMessage, Error>) {
        let waiting: CheckedContinuation<SftpMessage, Error>? = lock.withLock {
            guard result == nil else { return nil }
            result = value
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(with: value)
    }

    func message() async throws -> SftpMessage {
        try await withCheckedThrowingContinuation { continuation in
            let ready: Result<SftpMessage, Error>? = lock.withLock {
                if result == nil { waiter = continuation }
                return result
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    /// Waits for a plain "OK".
    func done() async throws {
        let message = try await message()
        guard message.type == SftpType.status else { throw Self.unexpected(message) }
        if let error = try Self.statusError(message) { throw error }
    }

    func handle() async throws -> [UInt8] {
        var reader = SftpReader(try await expect(SftpType.handle))
        return try reader.string()
    }

    /// Data from a read, or nil at the end of the file.
    func data() async throws -> [UInt8]? {
        guard let body = try await expectOrEnd(SftpType.data) else { return nil }
        var reader = SftpReader(body)
        return try reader.string()
    }

    func fileInfo() async throws -> FileInfo {
        var reader = SftpReader(try await expect(SftpType.attrs))
        return try reader.attributes()
    }

    /// Names from a listing, or nil after the last one.
    func names() async throws -> [DirectoryEntry]? {
        guard let body = try await expectOrEnd(SftpType.name) else { return nil }
        var reader = SftpReader(body)
        var entries: [DirectoryEntry] = []
        for _ in 0..<(try reader.u32()) {
            let name = try reader.string()
            _ = try reader.string() // the "ls -l" style line
            entries.append(DirectoryEntry(name: name, info: try reader.attributes()))
        }
        return entries
    }

    private func expect(_ type: UInt8) async throws -> [UInt8] {
        let message = try await message()
        if message.type == type { return message.body }
        throw try Self.statusError(message) ?? Self.unexpected(message)
    }

    private func expectOrEnd(_ type: UInt8) async throws -> [UInt8]? {
        do {
            return try await expect(type)
        } catch SftpError.status(SftpStatusCode.endOfFile, _) {
            return nil
        }
    }

    private static func statusError(_ message: SftpMessage) throws -> SftpError? {
        guard message.type == SftpType.status else { return nil }
        var reader = SftpReader(message.body)
        let code = try reader.u32()
        guard code != SftpStatusCode.ok else { return nil }
        let text = reader.isAtEnd ? "" : String(decoding: try reader.string(), as: UTF8.self)
        return .status(code: code, message: text)
    }

    private static func unexpected(_ message: SftpMessage) -> SftpError {
        .protocolViolation("answer of type \(message.type)")
    }
}
