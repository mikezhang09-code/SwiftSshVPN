import Foundation

/// How to start the process that carries an SFTP session.
public struct SftpLaunch: Sendable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    /// Runs once the login has finished or failed, to remove temporary credentials.
    public let cleanup: @Sendable () -> Void

    public init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cleanup: @escaping @Sendable () -> Void = {}
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.cleanup = cleanup
    }

    /// Starts the process and waits until the SFTP session is ready.
    public func connect(timeout: TimeInterval = 45) async throws -> SftpConnection {
        defer { cleanup() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        // The connection owns copies of our two pipe ends. Other programs the app starts must not
        // inherit them, or the pipes would stay open after ssh or the app has closed its end.
        let readFD = fcntl(output.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        let writeFD = fcntl(input.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard readFD >= 0, writeFD >= 0 else {
            if readFD >= 0 { close(readFD) }
            if writeFD >= 0 { close(writeFD) }
            throw SftpError.connectionLost("too many open files")
        }
        let log = ErrorOutput()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                log.finish()
            } else {
                log.append(data)
            }
        }
        do {
            try process.run()
        } catch {
            errors.fileHandleForReading.readabilityHandler = nil
            close(readFD)
            close(writeFD)
            throw error
        }
        for handle in [input.fileHandleForReading, input.fileHandleForWriting,
                       output.fileHandleForReading, output.fileHandleForWriting,
                       errors.fileHandleForWriting] {
            try? handle.close()
        }

        let connection = SftpConnection(readFD: readFD, writeFD: writeFD) {
            if process.isRunning { process.terminate() }
        }
        let timedOut = Flag()
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            timedOut.set()
            connection.close()
        }
        defer { timer.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await connection.handshake()
            } onCancel: {
                connection.close()
            }
            return connection
        } catch {
            connection.close()
            try Task.checkCancellation()
            if timedOut.isSet { throw SftpError.connectionLost("the server did not answer in time") }
            guard let sftpError = error as? SftpError, sftpError.isConnectionLost else { throw error }
            // ssh's explanation arrives on another pipe, possibly a moment later.
            await log.waitUntilFinished(seconds: 1)
            throw Self.explain(log.text)
        }
    }

    /// Turns ssh's error output into an error. Failures that a retry cannot fix become
    /// `rejected`, so a job that reconnects by itself does not repeat a failing login and get
    /// this address banned by the server.
    static func explain(_ output: String) -> SftpError {
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if lines.contains(where: { $0.contains("subsystem request failed") }) {
            return .rejected("File transfer (SFTP) is turned off on this server.")
        }
        if lines.contains(where: { $0.contains("Host key verification failed") }) {
            return .rejected("The server's host key does not match the one saved earlier. Check the server, then connect from the main window.")
        }
        if let denied = lines.last(where: { $0.contains("Permission denied") || $0.contains("Too many authentication failures") }) {
            return .rejected("The login failed: \(denied)")
        }
        return .connectionLost(lines.last)
    }
}

/// The last part of a process's error output.
private final class ErrorOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var finished = false

    func append(_ more: Data) {
        lock.withLock { data = (data + more).suffix(8192) }
    }

    func finish() {
        lock.withLock { finished = true }
    }

    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }

    private var isFinished: Bool { lock.withLock { finished } }

    func waitUntilFinished(seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !isFinished, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Keeps one SFTP session for browsing: opens it when needed and again after it was lost.
public actor SftpSession {
    private let connect: @Sendable () async throws -> SftpConnection
    private var opening: Task<SftpConnection, Error>?
    private var current: SftpConnection?
    private var closed = false

    public init(connect: @escaping @Sendable () async throws -> SftpConnection) {
        self.connect = connect
    }

    /// The open session, or a new one.
    public func files() async throws -> RemoteFiles {
        if closed { throw CancellationError() }
        if let current, current.isOpen { return RemoteFiles(current) }
        let task = opening ?? Task { [connect] in try await connect() }
        opening = task
        defer { if opening == task { opening = nil } }
        let connection = try await task.value
        if closed {
            connection.close()
            throw CancellationError()
        }
        current = connection
        return RemoteFiles(connection)
    }

    /// Runs `body`, and once more on a new session if the old one turns out to be dead. Only for
    /// requests that are safe to repeat.
    public func withFiles<T: Sendable>(_ body: @Sendable (RemoteFiles) async throws -> T) async throws -> T {
        let wasOpen = current?.isOpen ?? false
        do {
            return try await body(try await files())
        } catch let error as SftpError where error.isConnectionLost && wasOpen {
            return try await body(try await files())
        }
    }

    /// See `SftpConnection.checkAlive(within:)`. Nil when no session is open.
    @discardableResult
    public func checkConnection(within seconds: TimeInterval) async -> Bool? {
        guard let current, current.isOpen else { return nil }
        return await current.checkAlive(within: seconds)
    }

    public func close() {
        closed = true
        opening?.cancel()
        current?.close()
        current = nil
    }
}
