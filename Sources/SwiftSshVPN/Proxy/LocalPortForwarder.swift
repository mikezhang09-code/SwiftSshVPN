import Foundation
import Darwin

/// Runs a single SSH `-L localPort:remoteHost:remotePort` listener backed by `TunnelTransport`.
final class LocalPortForwarder: @unchecked Sendable {
    let rule: PortForwardRule
    private let transport: TunnelTransport
    private let acceptQueue = DispatchQueue(label: "com.swiftsshvpn.portforward.accept", qos: .userInitiated)
    private var listenFd: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var statsTimer: DispatchSourceTimer?

    private var connections: [ObjectIdentifier: ForwardConnection] = [:]
    private let lock = NSLock()
    private var stopped = false
    private var killSwitchBlocking = false
    private var pendingTx: UInt64 = 0
    private var pendingRx: UInt64 = 0
    private let onTraffic: (UInt64, UInt64) -> Void

    init(rule: PortForwardRule, transport: TunnelTransport, onTraffic: @escaping (UInt64, UInt64) -> Void) {
        self.rule = rule
        self.transport = transport
        self.onTraffic = onTraffic
    }

    func setKillSwitchBlocking(_ blocking: Bool, closeActiveFlows: Bool = true) {
        let toClose: [ForwardConnection] = lock.withLock {
            killSwitchBlocking = blocking
            guard blocking, closeActiveFlows else { return [] }
            let list = Array(connections.values)
            connections.removeAll()
            return list
        }
        toClose.forEach { $0.close() }
    }

    func start() throws {
        let localPort = UInt16(clamping: max(1, min(65535, rule.localPort)))
        let fd = try Socks5Dialer.createLoopbackListener(port: localPort)
        self.listenFd = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPending()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        self.acceptSource = source
        source.resume()

        let timer = DispatchSource.makeTimerSource(queue: acceptQueue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.flushTraffic()
        }
        self.statsTimer = timer
        timer.resume()

        transport.log("[PF -L] listening 127.0.0.1:\(rule.localPort) -> \(rule.remoteHost):\(rule.remotePort)")
    }

    func stop() {
        let active: [ForwardConnection] = lock.withLock {
            if stopped { return [] }
            stopped = true
            let list = Array(connections.values)
            connections.removeAll()
            return list
        }

        statsTimer?.cancel()
        statsTimer = nil
        acceptSource?.cancel()
        acceptSource = nil
        listenFd = -1

        for conn in active {
            conn.close()
        }
        flushTraffic()
    }

    private func recordTraffic(tx: UInt64, rx: UInt64) {
        lock.withLock {
            pendingTx &+= tx
            pendingRx &+= rx
        }
    }

    private func flushTraffic() {
        let (tx, rx) = lock.withLock { () -> (UInt64, UInt64) in
            let t = pendingTx
            let r = pendingRx
            pendingTx = 0
            pendingRx = 0
            return (t, r)
        }
        if tx > 0 || rx > 0 {
            onTraffic(tx, rx)
        }
    }

    private func acceptPending() {
        while listenFd >= 0 {
            var addr = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFd = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFd, $0, &len)
                }
            }
            if clientFd < 0 {
                if errno == EINTR { continue }
                break
            }

            let workerQueue = ProxyWorkerPool.nextQueue()
            let conn = ForwardConnection(
                clientFd: clientFd,
                transport: transport,
                localPort: rule.localPort,
                remoteHost: rule.remoteHost,
                remotePort: rule.remotePort,
                queue: workerQueue,
                onTraffic: { [weak self] tx, rx in self?.recordTraffic(tx: tx, rx: rx) },
                onClose: { [weak self] closed in
                    self?.lock.withLock {
                        self?.connections[ObjectIdentifier(closed)] = nil
                    }
                }
            )
            let shouldStart: Bool = lock.withLock {
                if stopped || killSwitchBlocking { return false }
                connections[ObjectIdentifier(conn)] = conn
                return true
            }
            if shouldStart {
                workerQueue.async {
                    conn.start()
                }
            } else {
                Darwin.close(clientFd)
            }
        }
    }
}

private final class ForwardConnection: @unchecked Sendable {
    private let clientStream: PosixStream
    private let transport: TunnelTransport
    private let localPort: Int
    private let remoteHost: String
    private let remotePort: Int
    private let queue: DispatchQueue
    private let onTraffic: (UInt64, UInt64) -> Void
    private let onClose: (ForwardConnection) -> Void

    private var relay: PosixRelay?
    private var dialStream: PosixStream?
    private var channel: Channel?
    private var channelSession: SocketSession?
    private var flowLease: PoolFlowLease?
    private var closed = false
    private var clientReadEOF = false
    /// Only the libssh2 pump needs its own staging buffer; the OpenSSH path relays through
    /// `PosixRelay`, which carries its own. Allocating eagerly cost every forwarded connection
    /// 256 KB it never touched.
    private var scratch: UnsafeMutablePointer<UInt8>?

    init(
        clientFd: Int32,
        transport: TunnelTransport,
        localPort: Int,
        remoteHost: String,
        remotePort: Int,
        queue: DispatchQueue,
        onTraffic: @escaping (UInt64, UInt64) -> Void,
        onClose: @escaping (ForwardConnection) -> Void
    ) {
        self.clientStream = PosixStream(fd: clientFd, queue: queue)
        self.transport = transport
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.queue = queue
        self.onTraffic = onTraffic
        self.onClose = onClose
    }

    deinit {
        scratch?.deallocate()
    }

    func start() {
        guard !closed else { return }
        clientStream.startSources(enableRead: false, enableWrite: false)
        clientStream.onError = { [weak self] _, _ in
            self?.closeOnQueue()
        }

        switch transport {
        case .openSsh(let pool, _):
            dialThroughPool(pool: pool, excluding: nil, isRetry: false)

        case .libssh2(let box):
            let session = box.current
            Task { [weak self] in
                await self?.openLibsshChannel(session: session)
            }
        }
    }

    /// Dials the forward's target through a pool worker, retrying once on a different worker when
    /// the first cannot establish the upstream connection. The flow lease is taken when the dial
    /// starts, so a dial in progress counts as load; every failure path ends it.
    private func dialThroughPool(pool: OpenSshPortPool, excluding: UInt16?, isRetry: Bool) {
        guard !closed else { return }
        guard let worker = pool.nextWorker(excluding: excluding) else {
            transport.log("[PF -L :\(localPort)] no tunnel worker available")
            closeOnQueue()
            return
        }
        let upPort = worker.port
        flowLease?.end()
        flowLease = pool.beginFlow(on: worker)

        dialStream = Socks5Dialer.dialPosix(
            to: remoteHost,
            port: remotePort,
            viaSocksPort: upPort,
            queue: queue
        ) { [weak self] result in
            guard let self else { return }
            self.dialStream = nil
            guard !self.closed else {
                if case .success(let (up, _)) = result { up.close() }
                return
            }
            switch result {
            case .success(let (upstream, leftover)):
                pool.recordDialSuccess(on: upPort, generation: worker.generation)
                if !leftover.isEmpty {
                    self.onTraffic(0, UInt64(leftover.count))
                    guard self.clientStream.writeData(leftover) else {
                        upstream.close()
                        self.closeOnQueue()
                        return
                    }
                }
                let posixRelay = PosixRelay(
                    client: self.clientStream,
                    upstream: upstream,
                    onBytes: { [weak self] tx, rx in
                        guard let self else { return }
                        if rx > 0 { self.flowLease?.noteUpstreamBytes() }
                        self.onTraffic(UInt64(tx), UInt64(rx))
                    },
                    onClose: { [weak self] in
                        self?.closeOnQueue()
                    }
                )
                self.relay = posixRelay
                posixRelay.start()

            case .failure(let err):
                self.flowLease?.end()
                self.flowLease = nil
                let failureKind = pool.recordDialFailure(on: upPort, error: err, generation: worker.generation)
                if !isRetry, pool.count > 1, failureKind.shouldRetryAlternateWorker {
                    self.transport.log("[PF -L :\(self.localPort)] worker :\(upPort) failed (\(err.localizedDescription)); retrying on another worker")
                    self.dialThroughPool(pool: pool, excluding: upPort, isRetry: true)
                    return
                }
                self.transport.log("[PF -L :\(self.localPort)] worker :\(upPort) failed: \(err.localizedDescription)")
                self.closeOnQueue()
            }
        }
    }

    private func openLibsshChannel(session: SocketSession) async {
        let ch = await session.tunnelTcp(
            host: remoteHost,
            port: Int32(remotePort),
            originatingHost: "127.0.0.1",
            originatingPort: Int32(localPort)
        ) { [weak self] _, out, _, eof in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                if let out, !out.isEmpty {
                    self.onTraffic(0, UInt64(out.count))
                    if !self.clientStream.writeData(out) {
                        self.closeOnQueue()
                        return
                    }
                }
                if eof {
                    self.clientStream.shutdownWrite()
                    if self.clientReadEOF {
                        self.closeOnQueue()
                    }
                }
            }
        }

        guard let ch else {
            let err = await session.lastErrorMessage()
            transport.log("[PF -L :\(localPort)] direct-tcpip failed: \(err)")
            close()
            return
        }

        queue.async { [weak self] in
            guard let self else { return }
            if self.closed {
                Task {
                    await ch.close()
                    session.unregister(channel: ch)
                }
                return
            }
            self.channel = ch
            self.channelSession = session
            session.activate(channel: ch)
            self.startLibsshPump(channel: ch)
        }
    }

    private func startLibsshPump(channel: Channel) {
        if scratch == nil {
            scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 262_144)
        }
        clientStream.onReadable = { [weak self] stream in
            guard let self, !self.closed, let scratch = self.scratch else { return }
            let n = Darwin.read(stream.fd, scratch, 262_144)
            if n > 0 {
                stream.setReadingEnabled(false)
                let payload = Data(bytes: scratch, count: n)
                self.onTraffic(UInt64(n), 0)
                Task { [weak self] in
                    await channel.send(payload) { sent in
                        self?.queue.async {
                            guard let self, !self.closed else { return }
                            if sent != n {
                                self.closeOnQueue()
                            } else {
                                self.clientStream.setReadingEnabled(true)
                            }
                        }
                    }
                }
            } else if n == 0 {
                self.clientReadEOF = true
                stream.setReadingEnabled(false)
            } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                self.closeOnQueue()
            }
        }
        clientStream.setReadingEnabled(true)
    }

    func close() {
        queue.async {
            self.closeOnQueue()
        }
    }

    private func closeOnQueue() {
        guard !closed else { return }
        closed = true
        flowLease?.end()
        flowLease = nil
        dialStream?.close()
        dialStream = nil
        if let relay {
            self.relay = nil
            relay.close()
        } else {
            clientStream.close()
        }
        if let ch = channel {
            let owningSession = channelSession
            channel = nil
            channelSession = nil
            Task {
                await ch.close()
                owningSession?.unregister(channel: ch)
            }
        }
        onClose(self)
    }
}
