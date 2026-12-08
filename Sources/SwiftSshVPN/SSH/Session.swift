import Foundation
import Network
import CSSH

protocol VpnSessionDelegate: AnyObject, Sendable {
    func verifyHostKey(hostname: String, port: Int, fingerprint: String, mismatch: Bool) async -> Bool
    func promptSecret(title: String, message: String) async -> String?
    func sessionConnected(session: SocketSession, remoteIP: String) async
    func sessionDisconnected(session: SocketSession, reason: String) async
    func sessionLog(_ message: String)
}

enum AuthMode: String, Codable, CaseIterable, Identifiable {
    case sshKey = "SSH Key"
    case password = "Password"

    var id: String { rawValue }
}

struct SshTargetConfig: Sendable {
    var hostname: String
    var port: Int
    var username: String
    var authMode: AuthMode
    var password: String
    var privateKeyPath: String
    var keyPassphrase: String
    /// Connect here instead of looking up `hostname`, which still names the server's host key.
    var dialAddress: String?
}

/// Weak holder stored inside `SessionActor` and referenced by `libssh2`'s `abstract` pointer
/// so C callbacks can never dereference a deallocated `Session` instance during teardown.
final class SessionCallbackContext: @unchecked Sendable {
    weak var session: Session?

    init(session: Session? = nil) {
        self.session = session
    }
}

class Session: @unchecked Sendable {
    var sessionActor: SessionActor
    private let callbackContext: SessionCallbackContext
    var _sessionHandleForEquality: OpaquePointer?

    private let channelsLock = NSLock()
    private var channels: [Channel] = []

    private let pumpLock = NSLock()
    private var pumpRunning = false
    private var pumpPending = false

    weak var delegate: VpnSessionDelegate?
    let config: SshTargetConfig
    let knownHostsPath: String
    var promptFunc: ((String) -> String)?
    var authenticatedKeyPath: String?
    var authenticatedSecret: String?

    static func getSession(from abstract: UnsafeRawPointer) -> Session? {
        let ptr = abstract.bindMemory(to: UnsafeRawPointer.self, capacity: 1)
        let ctx = Unmanaged<SessionCallbackContext>.fromOpaque(ptr.pointee).takeUnretainedValue()
        return ctx.session
    }

    init(
        config: SshTargetConfig,
        knownHostsPath: String,
        delegate: VpnSessionDelegate,
        send: @escaping socketCbType,
        recv: @escaping socketCbType,
        disconnect: @escaping disconnectCbType,
        debug: @escaping debugCbType
    ) {
        self.config = config
        self.knownHostsPath = knownHostsPath
        self.delegate = delegate
        let ctx = SessionCallbackContext()
        self.callbackContext = ctx
        self.sessionActor = SessionActor(fakeSetup: true)
        ctx.session = self
        let opaque = UnsafeMutableRawPointer(mutating: Unmanaged.passUnretained(ctx).toOpaque())
        self.sessionActor = SessionActor(
            send: send,
            recv: recv,
            disconnect: disconnect,
            debug: debug,
            callbackContext: ctx,
            opaque: opaque,
            retHandle: &_sessionHandleForEquality
        )
    }

    func log(_ message: String) {
        delegate?.sessionLog(message)
    }

    func activate(channel: Channel) {
        channelsLock.lock()
        channels.append(channel)
        channelsLock.unlock()
    }

    func unregister(channel: Channel) {
        channelsLock.lock()
        channels.removeAll { $0 == channel }
        channelsLock.unlock()
    }

    func snapshotChannels() -> [Channel] {
        channelsLock.lock()
        let copy = channels
        channelsLock.unlock()
        return copy
    }

    func tunnelTcp(
        host: String,
        port: Int32,
        originatingHost: String,
        originatingPort: Int32,
        readCallback: @escaping (Channel, Data?, Data?, Bool) async -> Void
    ) async -> Channel? {
        guard let handle = await sessionActor.tunnelTcp(
            host: host,
            port: port,
            originatingHost: originatingHost,
            originatingPort: originatingPort
        ) else {
            return nil
        }
        return Channel(session: self, channelHandle: handle.raw, readCallback: readCallback, type: "direct-tcpip")
    }

    func pingChannels() {
        pumpLock.lock()
        pumpPending = true
        if pumpRunning {
            pumpLock.unlock()
            return
        }
        pumpRunning = true
        pumpLock.unlock()

        Task {
            while true {
                let shouldContinue: Bool = pumpLock.withLock {
                    if !pumpPending {
                        pumpRunning = false
                        return false
                    }
                    pumpPending = false
                    return true
                }
                if !shouldContinue {
                    return
                }

                let copy = snapshotChannels()
                var removeList: [Channel] = []
                await withTaskGroup(of: (Channel, Bool).self) { group in
                    for channel in copy {
                        group.addTask {
                            let alive = await channel.ping()
                            return (channel, alive)
                        }
                    }
                    for await (channel, alive) in group where !alive {
                        removeList.append(channel)
                    }
                }
                if !removeList.isEmpty {
                    channelsLock.withLock {
                        channels.removeAll { ch in removeList.contains(ch) }
                    }
                }
            }
        }
    }

    func disconnect(reason: Int32 = SSH_DISCONNECT_BY_APPLICATION, description: String) async {
        await sessionActor.disconnect(reason: reason, description: description)
    }

    func lastErrorMessage() async -> String {
        let tunnelErr = await sessionActor.lastTunnelError
        return tunnelErr.isEmpty ? await sessionActor.lastError : tunnelErr
    }

    func getFingerprint() async -> String? {
        guard let bytes = await sessionActor.getFingerprintBytes() else { return nil }
        return "SHA256:" + Data(bytes).base64EncodedString()
    }

    func checkHostIntegrity() async -> Bool {
        guard let knownHosts = await sessionActor.makeKnownHost() else {
            return false
        }
        guard let keyAndType = await sessionActor.hostKey() else {
            log("SSH: unable to obtain remote host key")
            return false
        }
        let hostKeyType = LibsshKnownHost.keyTypeName(keyAndType.type)
        let fingerprint = await getFingerprint() ?? "Unknown"

        // First check the user's ~/.ssh/known_hosts (read-only) so already-trusted servers
        // don't prompt again, then check/update the app's own known_hosts file.
        if FileManager.default.fileExists(atPath: SshKeyDiscovery.userKnownHostsPath) {
            _ = await knownHosts.readFile(filename: SshKeyDiscovery.userKnownHostsPath)
        }
        if FileManager.default.fileExists(atPath: knownHostsPath) {
            _ = await knownHosts.readFile(filename: knownHostsPath)
        }

        let res = await sessionActor.checkKnownHost(knownHosts, hostName: config.hostname, port: Int32(config.port), key: keyAndType.key)
        switch res.status {
        case .match:
            log("SSH: host key matched known_hosts")
            return true
        case .notFound, .failure:
            let ok = await delegate?.verifyHostKey(hostname: config.hostname, port: config.port, fingerprint: fingerprint, mismatch: false) ?? false
            if ok {
                await persistKnownHostKey(hostKeyType: hostKeyType, key: keyAndType.key, replacingOld: false)
            }
            return ok
        case .keyMismatch:
            let ok = await delegate?.verifyHostKey(hostname: config.hostname, port: config.port, fingerprint: fingerprint, mismatch: true) ?? false
            if ok {
                await persistKnownHostKey(hostKeyType: hostKeyType, key: keyAndType.key, replacingOld: true)
            }
            return ok
        }
    }

    private func persistKnownHostKey(hostKeyType: String, key: [Int8], replacingOld: Bool) async {
        let dir = URL(fileURLWithPath: knownHostsPath).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        if replacingOld, let content = try? String(contentsOfFile: knownHostsPath, encoding: .utf8) {
            let plain = config.hostname
            let bracketed = "[\(config.hostname)]:\(config.port)"
            let filtered = content.split(separator: "\n").filter { line in
                let hostPart = line.split(separator: " ").first.map(String.init) ?? ""
                return hostPart != plain && hostPart != bracketed
            }
            try? (filtered.joined(separator: "\n") + (filtered.isEmpty ? "" : "\n")).write(toFile: knownHostsPath, atomically: true, encoding: .utf8)
        }

        if let fresh = await sessionActor.makeKnownHost() {
            if FileManager.default.fileExists(atPath: knownHostsPath) {
                _ = await fresh.readFile(filename: knownHostsPath)
            }
            if let err = await fresh.add(hostname: config.hostname, port: Int32(config.port), key: key, keyType: hostKeyType, comment: "SwiftSshVPN") {
                log("SSH: failed adding known_hosts entry: \(err)")
            } else if let err = await fresh.writeFile(filename: knownHostsPath) {
                log("SSH: failed writing known_hosts: \(err)")
            }
        }
    }

    func authenticate() async -> String? {
        let methods = await sessionActor.userAuthenticationList(username: config.username)
        log("SSH: server auth methods: \(methods)")
        if methods.isEmpty {
            return await sessionActor.authenticated ? nil : "Server returned no authentication methods"
        }

        var errors: [String] = []

        if config.authMode == .sshKey && methods.contains("publickey") {
            let candidates: [String]
            if !config.privateKeyPath.isEmpty {
                candidates = [config.privateKeyPath]
            } else {
                candidates = SshKeyDiscovery.discoverPrivateKeys()
            }

            for keyPath in candidates {
                guard FileManager.default.fileExists(atPath: keyPath) else { continue }
                var passphrase = config.keyPassphrase
                if passphrase.isEmpty && SshKeyDiscovery.keyFileRequiresPassphrase(path: keyPath) {
                    passphrase = await delegate?.promptSecret(
                        title: "Key Passphrase",
                        message: "Enter passphrase for \(URL(fileURLWithPath: keyPath).lastPathComponent)"
                    ) ?? ""
                }
                let pubPath = SshKeyDiscovery.publicKeyPath(forPrivateKeyPath: keyPath)
                log("SSH: trying publickey \(URL(fileURLWithPath: keyPath).lastPathComponent)")
                if let err = await sessionActor.userAuthPublicKeyFromFile(
                    username: config.username,
                    passPhrase: passphrase,
                    publicKeyPath: pubPath,
                    privateKeyPath: keyPath
                ) {
                    log("SSH: key \(URL(fileURLWithPath: keyPath).lastPathComponent) failed: \(err)")
                    errors.append(err)
                } else {
                    authenticatedKeyPath = keyPath
                    authenticatedSecret = passphrase
                    return nil
                }
            }
        }

        if methods.contains("password") && (config.authMode == .password || !config.password.isEmpty) {
            var password = config.password
            if password.isEmpty {
                password = await delegate?.promptSecret(
                    title: "SSH Password",
                    message: "Enter password for \(config.username)@\(config.hostname)"
                ) ?? ""
            }
            if !password.isEmpty {
                log("SSH: trying password authentication")
                if let err = await sessionActor.userAuthPassword(username: config.username, password: password) {
                    errors.append(err)
                } else {
                    authenticatedKeyPath = nil
                    authenticatedSecret = password
                    return nil
                }
            }
        }

        if methods.contains("keyboard-interactive") {
            log("SSH: trying keyboard-interactive authentication")
            let promptAnswers = NSLock()
            let semaphore = DispatchSemaphore(value: 0)
            var currentPromptValue = ""
            promptFunc = { [weak self] challenge in
                guard let self else { return "" }
                if !self.config.password.isEmpty && challenge.lowercased().contains("password") {
                    return self.config.password
                }
                Task {
                    let entered = await self.delegate?.promptSecret(title: "Authentication Challenge", message: challenge) ?? ""
                    promptAnswers.withLock {
                        currentPromptValue = entered
                    }
                    semaphore.signal()
                }
                semaphore.wait()
                return promptAnswers.withLock { currentPromptValue }
            }
            if let err = await sessionActor.userAuthKeyboardInteractive(username: config.username) {
                errors.append(err)
            } else {
                return nil
            }
        }

        return errors.last ?? "No supported authentication method succeeded (\(methods))"
    }
}

final class SocketSession: Session, @unchecked Sendable {
    let connection: NWConnection
    private static let networkQueue = DispatchQueue(label: "com.swiftsshvpn.network", qos: .userInitiated)

    private var buffer = Data()
    private var bufferReadOffset = 0
    private var bufferEOF = false
    private var bufferError: NWError?
    private let bufferLock = NSLock()

    private var sendError: NWError?
    private let sendErrorLock = NSLock()
    private var pendingSendBytes = 0
    private let sendHighWaterMark = 2 * 1024 * 1024
    private let sendLowWaterMark = 512 * 1024

    private let stateLock = NSLock()
    private var closed = false
    private var dropHandled = false
    private var keepaliveTask: Task<Void, Never>?
    private var viabilityLossTask: Task<Void, Never>?
    private var handshakeDeadlineTask: Task<Void, Never>?
    private var handshakeFinished = false
    private var ioTraceBudget = 0

    /// How long the TCP connect plus the SSH handshake may take before the session gives up.
    /// Neither step waits for the user (host key approval and passwords come after it), so a
    /// session still short of a finished handshake by then is on a path that is not carrying
    /// SSH. Round 7b: a failover target accepted TCP but never finished the handshake, and the
    /// CSSH session waited 2 minutes for the server to close it; a later one sat in
    /// "TCP preparing" until the user gave up.
    static let defaultHandshakeDeadlineSeconds: TimeInterval = 30

    static func handshakeTimeoutReason(hostname: String, port: Int, seconds: TimeInterval) -> String {
        "Timed out after \(Int(seconds.rounded())) s waiting for the SSH handshake with \(hostname):\(port); the network may not be carrying SSH to this server"
    }

    private func traceIO(_ message: String) {
        let shouldLog: Bool = stateLock.withLock {
            guard ioTraceBudget > 0 else { return false }
            ioTraceBudget -= 1
            return true
        }
        if shouldLog {
            log(message)
        }
    }

    var isClosed: Bool {
        stateLock.withLock { closed }
    }

    var resolvedRemoteIP: String?

    init(
        config: SshTargetConfig,
        knownHostsPath: String,
        delegate: VpnSessionDelegate,
        handshakeDeadlineSeconds: TimeInterval = SocketSession.defaultHandshakeDeadlineSeconds
    ) {
        let send: socketCbType = { socket, buffer, length, flags, abstract in
            SocketSession.sendCallback(socket: socket, buffer: buffer, length: length, flags: flags, abstract: abstract)
        }
        let recv: socketCbType = { socket, buffer, length, flags, abstract in
            SocketSession.recvCallback(socket: socket, buffer: buffer, length: length, flags: flags, abstract: abstract)
        }
        let disconnect: disconnectCbType = { _, _, _, _, _, _, abstract in
            guard let session = Session.getSession(from: abstract) else { return }
            Task {
                await session.disconnect(reason: SSH_DISCONNECT_CONNECTION_LOST, description: "Remote disconnected")
            }
        }
        let debug: debugCbType = { _, _, messagePtr, messageLen, _, _, abstract in
            guard let session = Session.getSession(from: abstract) else { return }
            let msg = String(data: Data(bytes: messagePtr, count: Int(messageLen)), encoding: .utf8) ?? ""
            if !msg.isEmpty {
                session.log("SSH debug: \(msg)")
            }
        }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        let port = NWEndpoint.Port(integerLiteral: UInt16(clamping: config.port))
        self.connection = NWConnection(host: NWEndpoint.Host(config.dialAddress ?? config.hostname), port: port, using: parameters)

        super.init(
            config: config,
            knownHostsPath: knownHostsPath,
            delegate: delegate,
            send: send,
            recv: recv,
            disconnect: disconnect,
            debug: debug
        )

        log("Connecting TCP to \(config.hostname):\(config.port)...")
        connection.stateUpdateHandler = { [weak self] state in
            self?.handleConnectionState(state)
        }
        connection.viabilityUpdateHandler = { [weak self] viable in
            guard let self else { return }
            self.log("TCP viability: \(viable)")
            let oldTask = self.stateLock.withLock { () -> Task<Void, Never>? in
                let old = self.viabilityLossTask
                self.viabilityLossTask = nil
                return old
            }
            oldTask?.cancel()
            if !viable {
                let task = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard let self, !Task.isCancelled, !self.isClosed else { return }
                    self.handleDrop(reason: "TCP path lost viability")
                }
                self.stateLock.withLock {
                    if !self.closed {
                        self.viabilityLossTask = task
                    } else {
                        task.cancel()
                    }
                }
            }
        }
        let deadline = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, handshakeDeadlineSeconds) * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.isClosed else { return }
            guard !self.stateLock.withLock({ self.handshakeFinished }) else { return }
            self.handleDrop(reason: SocketSession.handshakeTimeoutReason(
                hostname: self.config.hostname,
                port: self.config.port,
                seconds: handshakeDeadlineSeconds
            ))
        }
        stateLock.withLock { handshakeDeadlineTask = deadline }
        connection.start(queue: SocketSession.networkQueue)
    }

    private func cancelHandshakeDeadline(finished: Bool) {
        let task = stateLock.withLock { () -> Task<Void, Never>? in
            if finished { handshakeFinished = true }
            let t = handshakeDeadlineTask
            handshakeDeadlineTask = nil
            return t
        }
        task?.cancel()
    }

    func shutdown(reason: String? = nil) {
        let shouldCancel: Bool = stateLock.withLock {
            if closed {
                return false
            }
            closed = true
            return true
        }
        keepaliveTask?.cancel()
        keepaliveTask = nil
        cancelHandshakeDeadline(finished: false)
        let vTask = stateLock.withLock { () -> Task<Void, Never>? in
            let t = viabilityLossTask
            viabilityLossTask = nil
            return t
        }
        vTask?.cancel()
        if shouldCancel {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        Task { [self] in
            await self.sessionActor.abortPendingTasks()
        }
        if let reason {
            let shouldNotify: Bool = stateLock.withLock {
                if dropHandled { return false }
                dropHandled = true
                return true
            }
            if shouldNotify {
                let del = delegate
                delegate = nil
                Task {
                    await del?.sessionDisconnected(session: self, reason: reason)
                }
            }
        } else {
            delegate = nil
        }
    }

    private func handleConnectionState(_ state: NWConnection.State) {
        switch state {
        case .preparing:
            log("TCP preparing...")
        case .waiting(let err):
            log("TCP waiting: \(err.localizedDescription)")
            if case .posix(let code) = err,
               code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH || code == .ETIMEDOUT {
                handleDrop(reason: "Could not reach \(config.hostname):\(config.port) (\(err.localizedDescription))")
            }
        case .ready:
            resolvedRemoteIP = extractRemoteIP()
            log("TCP connected (remote IP: \(resolvedRemoteIP ?? config.hostname))")
            startIO()
            Task {
                await setupSshConnection()
            }
        case .failed(let err):
            handleDrop(reason: "Network connection failed: \(err.localizedDescription)")
        case .cancelled:
            log("TCP connection closed")
        default:
            break
        }
    }

    private func extractRemoteIP() -> String? {
        if let endpoint = connection.currentPath?.remoteEndpoint,
           case .hostPort(let host, _) = endpoint {
            let raw: String
            switch host {
            case .ipv4(let addr):
                raw = "\(addr)"
            case .ipv6(let addr):
                raw = "\(addr)"
            case .name(let name, _):
                raw = name
            @unknown default:
                raw = ""
            }
            let stripped = raw.split(separator: "%").first.map(String.init) ?? raw
            if !stripped.isEmpty {
                return stripped
            }
        }
        return SocketSession.resolveIPv4(hostname: config.dialAddress ?? config.hostname)
    }

    static func resolveIPv4(hostname: String) -> String? {
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_INET,
            ai_socktype: SOCK_STREAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, nil, &hints, &res) == 0, let first = res else {
            return nil
        }
        defer { freeaddrinfo(res) }
        guard let addrPtr = first.pointee.ai_addr,
              first.pointee.ai_addrlen >= MemoryLayout<sockaddr_in>.size else {
            return nil
        }
        var addr = sockaddr_in()
        memcpy(&addr, addrPtr, MemoryLayout<sockaddr_in>.size)
        return String(cString: inet_ntoa(addr.sin_addr))
    }

    private func startIO() {
        connection.receive(minimumIncompleteLength: 0, maximumLength: 64 * 1024) { [weak self] data, context, isComplete, error in
            guard let self else { return }
            var restart = true
            self.bufferLock.lock()
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.traceIO("[SSH IO] recv \(data.count)B")
            }
            if let error {
                self.bufferError = error
                restart = false
            }
            if let context, isComplete && context.isFinal {
                self.bufferEOF = true
                restart = false
            }
            self.bufferLock.unlock()

            self.pingChannels()
            Task { await self.sessionActor.pingTasks() }

            if restart && !self.isClosed {
                self.startIO()
            } else if !self.isClosed {
                self.handleDrop(reason: error?.localizedDescription ?? "Remote host closed the connection")
            }
        }
    }

    private func setupSshConnection() async {
        log("SSH: starting handshake...")
        let hs = await sessionActor.handshake()
        guard hs == 0 else {
            handleDrop(reason: "SSH handshake failed: \(libSsh2ErrorToString(error: hs))")
            return
        }
        cancelHandshakeDeadline(finished: true)

        let banner = await sessionActor.getBanner()
        if !banner.isEmpty {
            log("SSH: server banner: \(banner)")
        }

        guard await checkHostIntegrity() else {
            handleDrop(reason: "Host key verification cancelled or failed")
            return
        }

        if let authError = await authenticate() {
            handleDrop(reason: authError)
            return
        }

        guard await sessionActor.authenticated else {
            handleDrop(reason: "Authentication did not complete")
            return
        }

        let remoteIP = resolvedRemoteIP ?? SocketSession.resolveIPv4(hostname: config.dialAddress ?? config.hostname) ?? config.hostname
        log("SSH: authenticated successfully")
        stateLock.withLock { ioTraceBudget = 24 }
        startKeepaliveLoop()
        await delegate?.sessionConnected(session: self, remoteIP: remoteIP)
    }

    private func startKeepaliveLoop() {
        keepaliveTask?.cancel()
        keepaliveTask = Task { [weak self] in
            var consecutiveFailures = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, !Task.isCancelled, !self.isClosed else { return }
                let rc = await self.sessionActor.sendKeepalive()
                if rc == 0 || rc == LIBSSH2_ERROR_EAGAIN {
                    consecutiveFailures = 0
                } else {
                    consecutiveFailures += 1
                    self.log("SSH keepalive failed (code \(rc), streak=\(consecutiveFailures))")
                    if consecutiveFailures >= 2 {
                        self.handleDrop(reason: "SSH keepalive failed (\(libSsh2ErrorToString(error: rc)))")
                        return
                    }
                }
            }
        }
    }

    private func handleDrop(reason: String) {
        let shouldHandle: Bool = stateLock.withLock {
            if dropHandled || closed {
                return false
            }
            dropHandled = true
            return true
        }
        if !shouldHandle {
            return
        }
        let del = delegate
        shutdown()
        Task {
            await del?.sessionDisconnected(session: self, reason: reason)
        }
    }

    private static func errorToErrno(_ error: NWError?) -> ssize_t {
        guard let error else { return -1 }
        switch error {
        case .posix(let code):
            return ssize_t(-code.rawValue)
        default:
            return -1
        }
    }

    private static func sendCallback(
        socket: libssh2_socket_t,
        buffer: UnsafeRawPointer,
        length: size_t,
        flags: CInt,
        abstract: UnsafeRawPointer
    ) -> ssize_t {
        guard let session = Session.getSession(from: abstract) as? SocketSession, !session.isClosed else {
            return ssize_t(-EPIPE)
        }

        session.sendErrorLock.lock()
        if let pending = session.sendError {
            session.sendErrorLock.unlock()
            return errorToErrno(pending)
        }
        if session.pendingSendBytes + Int(length) > session.sendHighWaterMark {
            session.sendErrorLock.unlock()
            return ssize_t(-EAGAIN)
        }
        session.pendingSendBytes += Int(length)
        session.sendErrorLock.unlock()

        let data = Data(bytes: buffer, count: length)
        session.traceIO("[SSH IO] send \(data.count)B")
        session.connection.send(content: data, completion: .contentProcessed { [weak session] error in
            guard let session else { return }
            if let error {
                session.log("[SSH IO] send error: \(error.localizedDescription)")
                session.sendErrorLock.lock()
                if session.sendError == nil { session.sendError = error }
                session.pendingSendBytes = max(0, session.pendingSendBytes - data.count)
                session.sendErrorLock.unlock()
                Task { await session.sessionActor.pingTasks() }
            } else {
                session.outboundSendCompleted(bytes: data.count)
            }
        })
        return ssize_t(length)
    }

    private static func recvCallback(
        socket: libssh2_socket_t,
        buffer: UnsafeRawPointer,
        length: size_t,
        flags: CInt,
        abstract: UnsafeRawPointer
    ) -> ssize_t {
        guard let session = Session.getSession(from: abstract) as? SocketSession, !session.isClosed else {
            return 0
        }

        let dst = UnsafeMutablePointer<UInt8>(OpaquePointer(buffer))
        session.bufferLock.lock()
        let available = session.buffer.count - session.bufferReadOffset
        let consumed = min(length, available)
        if consumed > 0 {
            let start = session.bufferReadOffset
            session.buffer.copyBytes(to: dst, from: start..<(start + consumed))
            session.bufferReadOffset = start + consumed
            if session.bufferReadOffset == session.buffer.count {
                session.buffer.removeAll(keepingCapacity: session.buffer.count <= 262_144)
                session.bufferReadOffset = 0
            } else if session.bufferReadOffset >= 65_536 && session.bufferReadOffset * 2 >= session.buffer.count {
                session.buffer.removeFirst(session.bufferReadOffset)
                session.bufferReadOffset = 0
            }
            session.bufferLock.unlock()
            return ssize_t(consumed)
        }
        let err = session.bufferError
        let eof = session.bufferEOF
        session.bufferLock.unlock()

        if let err {
            return errorToErrno(err)
        }
        if eof {
            return 0
        }
        return ssize_t(-EAGAIN)
    }

    private func outboundSendCompleted(bytes: Int) {
        sendErrorLock.withLock {
            pendingSendBytes = max(0, pendingSendBytes - bytes)
        }
        Task { await sessionActor.pingTasks() }
    }
}
