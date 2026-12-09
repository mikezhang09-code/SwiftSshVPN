import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum ControlSocketError: Error, Equatable, LocalizedError {
    /// Nothing listens: the app is not running, or command-line control is off.
    case notListening
    case pathTooLong
    /// Another copy of the app already listens there.
    case inUse
    case system(String, Int32)
    case badAnswer
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .notListening:
            return "SwiftSshVPN is not running, or command-line control is off. Turn it on in the app: Preferences > Allow command-line control."
        case .pathTooLong:
            return "The control socket's path is too long."
        case .inUse:
            return "Another copy of SwiftSshVPN already offers command-line control."
        case .system(let call, let code):
            return "\(call) failed: \(String(cString: strerror(code)))"
        case .badAnswer:
            return "The app sent an answer that could not be read."
        case .timedOut:
            return "The app did not answer in time."
        }
    }
}

enum UnixSocket {
    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw ControlSocketError.pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        return address
    }

    static func make() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlSocketError.system("socket", errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        return fd
    }

    static func connect(_ fd: Int32, _ path: String) throws {
        var address = try address(path)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            let code = errno
            if code == ENOENT || code == ECONNREFUSED { throw ControlSocketError.notListening }
            throw ControlSocketError.system("connect", code)
        }
    }

    static func setTimeout(_ fd: Int32, seconds: TimeInterval) {
        var value = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - floor(seconds)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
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

    /// Reads up to the first newline. Nil on end of stream, a timeout or a line that is too long.
    static func readLine(_ fd: Int32, limit: Int) -> Data? {
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count <= 0 { return nil }
            if let newline = buffer[..<count].firstIndex(of: UInt8(ascii: "\n")) {
                line.append(contentsOf: buffer[..<newline])
                return line
            }
            line.append(contentsOf: buffer[..<count])
            if line.count > limit { return nil }
        }
    }
}

/// Listens on a Unix socket for `swiftsshvpnctl`. Only processes of the same user are served:
/// the socket file is readable and writable by its owner only, and each caller's user is
/// checked as well.
public final class ControlServer: @unchecked Sendable {
    public typealias Handler = @Sendable (ControlRequest) async -> ControlResponse

    public let path: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "ControlServer")
    private let lock = NSLock()
    private var source: DispatchSourceRead?
    private var boundInode: ino_t?

    public init(path: String, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    public func start() throws {
        let fd = try UnixSocket.make()
        do {
            try removeStaleSocket()
            var address = try UnixSocket.address(path)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else { throw ControlSocketError.system("bind", errno) }
            guard chmod(path, 0o600) == 0 else { throw ControlSocketError.system("chmod", errno) }
            guard listen(fd, 16) == 0 else { throw ControlSocketError.system("listen", errno) }
        } catch {
            close(fd)
            throw error
        }
        var info = stat()
        let inode: ino_t? = lstat(path, &info) == 0 ? info.st_ino : nil
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptOne(fd) }
        source.setCancelHandler { close(fd) }
        lock.locked {
            self.source = source
            boundInode = inode
        }
        source.resume()
    }

    public func stop() {
        let (source, inode): (DispatchSourceRead?, ino_t?) = lock.locked {
            defer {
                self.source = nil
                boundInode = nil
            }
            return (self.source, boundInode)
        }
        source?.cancel()
        // Only our own socket: a later copy of the app may have taken the path over.
        var info = stat()
        if let inode, lstat(path, &info) == 0, info.st_ino == inode { unlink(path) }
    }

    deinit {
        source?.cancel()
    }

    /// A socket file left by an app that ended without cleaning up. One that still answers
    /// belongs to another running copy, and is left alone.
    private func removeStaleSocket() throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFSOCK else { throw ControlSocketError.inUse }
        let probe = try UnixSocket.make()
        defer { close(probe) }
        if (try? UnixSocket.connect(probe, path)) != nil { throw ControlSocketError.inUse }
        unlink(path)
    }

    private func acceptOne(_ listener: Int32) {
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
            close(client)
            return
        }
        #endif
        UnixSocket.setTimeout(client, seconds: 5)
        let handler = handler
        DispatchQueue.global(qos: .userInitiated).async {
            let response: ControlResponse
            if let line = UnixSocket.readLine(client, limit: ControlCoding.maxLineBytes),
               let request = try? ControlCoding.decode(ControlRequest.self, from: line) {
                response = Self.wait { await handler(request) }
            } else {
                response = .failure("The request could not be read.")
            }
            if let data = try? ControlCoding.encode(response) { _ = UnixSocket.writeAll(client, data) }
            close(client)
        }
    }

    /// Runs `body` and blocks this worker thread until it is done.
    private static func wait(_ body: @escaping @Sendable () async -> ControlResponse) -> ControlResponse {
        let done = DispatchSemaphore(value: 0)
        let box = ResponseBox()
        Task {
            box.value = await body()
            done.signal()
        }
        done.wait()
        return box.value ?? .failure("No answer.")
    }
}

private final class ResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ControlResponse?
    var value: ControlResponse? {
        get { lock.locked { stored } }
        set { lock.locked { stored = newValue } }
    }
}

public enum ControlClient {
    /// Sends one request and returns the answer.
    public static func send(_ request: ControlRequest, to path: String, timeout: TimeInterval = 60) throws -> ControlResponse {
        let fd = try UnixSocket.make()
        defer { close(fd) }
        try UnixSocket.connect(fd, path)
        UnixSocket.setTimeout(fd, seconds: timeout)
        guard UnixSocket.writeAll(fd, try ControlCoding.encode(request)) else {
            throw ControlSocketError.system("write", errno)
        }
        guard let line = UnixSocket.readLine(fd, limit: 64 << 20) else {
            throw errno == EAGAIN || errno == EWOULDBLOCK ? ControlSocketError.timedOut : ControlSocketError.badAnswer
        }
        do {
            return try ControlCoding.decode(ControlResponse.self, from: line)
        } catch {
            throw ControlSocketError.badAnswer
        }
    }
}

private extension NSLock {
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
