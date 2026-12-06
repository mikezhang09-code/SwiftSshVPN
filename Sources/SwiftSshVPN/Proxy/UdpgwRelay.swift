import Foundation
import Darwin

enum UdpgwAddress: Equatable, Hashable {
    case ipv4(Data)  // 4 bytes network order
    case ipv6(Data)  // 16 bytes network order
}

struct UdpgwFrame: Equatable {
    let flags: UInt8
    let connId: UInt16
    let address: UdpgwAddress
    let port: UInt16
    let payload: Data
}

/// Wire framing for `badvpn-udpgw` (`[2B LE size][1B flags][2B LE connId][4B/16B IP][2B BE port][payload]`).
enum UdpgwProtocol {
    static let flagKeepalive: UInt8 = 0x01
    static let flagRebind: UInt8 = 0x02
    static let flagDns: UInt8 = 0x04
    static let flagIPv6: UInt8 = 0x08

    static func encodeFrame(
        flags: UInt8 = 0,
        connId: UInt16,
        address: UdpgwAddress,
        port: UInt16,
        payload: Data
    ) -> Data {
        var effectiveFlags = flags
        let addrBytes: Data
        switch address {
        case .ipv4(let data):
            addrBytes = data.count == 4 ? data : Data([0, 0, 0, 0])
        case .ipv6(let data):
            effectiveFlags |= flagIPv6
            addrBytes = data.count == 16 ? data : Data(repeating: 0, count: 16)
        }

        let bodyLen = 1 + 2 + addrBytes.count + 2 + payload.count
        guard bodyLen <= Int(UInt16.max) else { return Data() }

        var frame = Data(capacity: 2 + bodyLen)
        var sizeLE = UInt16(bodyLen).littleEndian
        var connIdLE = connId.littleEndian
        var portBE = port.bigEndian
        frame.append(Data(bytes: &sizeLE, count: 2))
        frame.append(effectiveFlags)
        frame.append(Data(bytes: &connIdLE, count: 2))
        frame.append(addrBytes)
        frame.append(Data(bytes: &portBE, count: 2))
        frame.append(payload)
        return frame
    }

    static func extractFrames(from buffer: inout Data) -> [UdpgwFrame] {
        var frames: [UdpgwFrame] = []
        while buffer.count >= 2 {
            let b0 = UInt16(buffer[buffer.startIndex])
            let b1 = UInt16(buffer[buffer.startIndex + 1])
            let bodyLen = Int(b0 | (b1 << 8))
            guard bodyLen >= 9 else {
                // Keepalive minimal frame can be 9 bytes (1 flags + 2 conid + 4 ipv4 + 2 port)
                if buffer.count < 2 + bodyLen { break }
                buffer.removeFirst(2 + bodyLen)
                continue
            }
            guard buffer.count >= 2 + bodyLen else { break }

            let base = buffer.startIndex + 2
            let flags = buffer[base]
            let c0 = UInt16(buffer[base + 1])
            let c1 = UInt16(buffer[base + 2])
            let connId = c0 | (c1 << 8)
            let isV6 = (flags & flagIPv6) != 0
            let addrLen = isV6 ? 16 : 4
            let minBodyLen = 1 + 2 + addrLen + 2
            guard bodyLen >= minBodyLen else {
                buffer.removeFirst(2 + bodyLen)
                continue
            }

            let addrStart = base + 3
            let addrData = Data(buffer[addrStart..<(addrStart + addrLen)])
            let portOff = addrStart + addrLen
            let p0 = UInt16(buffer[portOff])
            let p1 = UInt16(buffer[portOff + 1])
            let port = (p0 << 8) | p1
            let payloadStart = portOff + 2
            let payload = Data(buffer[payloadStart..<(base + bodyLen)])
            buffer.removeFirst(2 + bodyLen)

            if (flags & flagKeepalive) != 0 {
                continue
            }
            let address: UdpgwAddress = isV6 ? .ipv6(addrData) : .ipv4(addrData)
            frames.append(UdpgwFrame(flags: flags, connId: connId, address: address, port: port, payload: payload))
        }
        return frames
    }

    /// Builds a SOCKS5 UDP ASSOCIATE reply header + payload (`00 00 00 <atyp> <addr> <portBE> <payload>`).
    static func buildSocks5UdpReply(from frame: UdpgwFrame) -> Data {
        var out = Data(capacity: 24 + frame.payload.count)
        out.append(contentsOf: [0x00, 0x00, 0x00])
        switch frame.address {
        case .ipv4(let bytes):
            out.append(0x01)
            out.append(bytes)
        case .ipv6(let bytes):
            out.append(0x04)
            out.append(bytes)
        }
        var portBE = frame.port.bigEndian
        out.append(Data(bytes: &portBE, count: 2))
        out.append(frame.payload)
        return out
    }
}

/// Optional non-53 UDP relay using a persistent SSH TCP tunnel to remote `127.0.0.1:<udpgwPort>`.
/// Runs all state on `queue` (`Socks5Server.udpQueue`). Silently falls back to DNS-only if absent on VPS.
final class UdpgwRelayClient: @unchecked Sendable {
    private struct SessionKey: Hashable {
        let clientAddrData: Data
        let address: UdpgwAddress
        let port: UInt16
    }

    private struct SessionEntry {
        let key: SessionKey
        let clientAddr: sockaddr_storage
        let addrLen: socklen_t
        var lastUsedNs: UInt64
    }

    private enum ProbeState {
        case probing
        case active
        case unavailable(untilNs: UInt64)
        case stopped
    }

    private let transport: TunnelTransport
    private let udpgwPort: UInt16
    private let queue: DispatchQueue
    private let onTraffic: (UInt64, UInt64) -> Void
    private let onUdpReply: (Data, sockaddr_storage, socklen_t) -> Void
    private let onQueueFullDrop: () -> Void

    /// The most bytes of udpgw frames that may wait to be written to the worker (or in flight
    /// on the libssh channel). UDP may be dropped, and a stalled worker otherwise lets this
    /// queue grow without bound (plan N8). One second of a busy video call is about 300 KB.
    static let maxQueuedFrameBytes = 1 << 20

    private var libsshBytesInFlight = 0
    private var state: ProbeState = .probing
    private var dialStream: PosixStream?
    private var stream: PosixStream?
    private var libsshChannel: Channel?
    private var libsshChannelSession: SocketSession?
    private var flowLease: PoolFlowLease?
    private var rxBuffer = Data()
    private var scratch = [UInt8](repeating: 0, count: 65_536)
    private var keepaliveTimer: DispatchSourceTimer?

    private var keyToConnId: [SessionKey: UInt16] = [:]
    private var connIdToSession: [UInt16: SessionEntry] = [:]
    private var nextConnId: UInt16 = 1

    var isReady: Bool {
        if case .active = state { return true }
        return false
    }

    init(
        transport: TunnelTransport,
        udpgwPort: UInt16,
        queue: DispatchQueue,
        onTraffic: @escaping (UInt64, UInt64) -> Void,
        onUdpReply: @escaping (Data, sockaddr_storage, socklen_t) -> Void,
        onQueueFullDrop: @escaping () -> Void = {}
    ) {
        self.transport = transport
        self.udpgwPort = udpgwPort
        self.queue = queue
        self.onTraffic = onTraffic
        self.onUdpReply = onUdpReply
        self.onQueueFullDrop = onQueueFullDrop
    }

    /// Whether a frame of `frameBytes` may be queued when `queuedBytes` already wait.
    static func admitsFrame(frameBytes: Int, queuedBytes: Int, limit: Int = maxQueuedFrameBytes) -> Bool {
        queuedBytes + frameBytes <= limit
    }

    func startProbe() {
        queue.async { [weak self] in
            self?.probeOrConnect(isInitialProbe: true)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.state = .stopped
            self.teardownConnection()
            self.keyToConnId.removeAll()
            self.connIdToSession.removeAll()
        }
    }

    /// Drops active UDP sessions and underlying relay stream when the proxy kill switch activates,
    /// without permanently stopping `UdpgwRelayClient` so recovery remains possible once unblocked.
    func closeActiveSessions() {
        queue.async { [weak self] in
            guard let self else { return }
            self.teardownConnection()
            self.keyToConnId.removeAll()
            self.connIdToSession.removeAll()
            if case .active = self.state {
                self.state = .unavailable(untilNs: DispatchTime.now().uptimeNanoseconds &+ 1_000_000_000)
            }
        }
    }

    func forward(
        address: UdpgwAddress,
        dstPort: UInt16,
        payload: Data,
        from clientAddr: sockaddr_storage,
        addrLen: socklen_t
    ) {
        // Already executing on `queue` (`udpQueue`)
        guard case .active = state else {
            if case .unavailable(let untilNs) = state,
               DispatchTime.now().uptimeNanoseconds >= untilNs {
                state = .probing
                probeOrConnect(isInitialProbe: false)
            }
            return
        }

        let clientAddrData: Data = withUnsafeBytes(of: clientAddr) { raw in
            Data(raw.prefix(Int(addrLen)))
        }
        let key = SessionKey(clientAddrData: clientAddrData, address: address, port: dstPort)
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let connId: UInt16
        if let existing = keyToConnId[key] {
            connId = existing
            connIdToSession[connId]?.lastUsedNs = nowNs
        } else {
            evictStaleSessions(nowNs: nowNs)
            guard let allocated = allocateConnId() else { return }
            connId = allocated
            keyToConnId[key] = connId
            connIdToSession[connId] = SessionEntry(
                key: key,
                clientAddr: clientAddr,
                addrLen: addrLen,
                lastUsedNs: nowNs
            )
        }

        let frame = UdpgwProtocol.encodeFrame(
            flags: 0,
            connId: connId,
            address: address,
            port: dstPort,
            payload: payload
        )
        guard !frame.isEmpty else { return }
        guard sendRawFrame(frame) else { return }
        onTraffic(UInt64(payload.count), 0)
    }

    // MARK: - Connection Lifecycle (all on `queue`)

    private func probeOrConnect(isInitialProbe: Bool) {
        teardownConnection()

        switch transport {
        case .openSsh(let pool, _):
            guard let worker = pool.nextWorker() else {
                markUnavailable(retrySeconds: 10)
                return
            }
            let socksPort = worker.port
            self.dialStream = Socks5Dialer.dialPosix(
                to: "127.0.0.1",
                port: Int(udpgwPort),
                viaSocksPort: socksPort,
                queue: queue,
                timeoutSeconds: 1.5
            ) { [weak self] result in
                guard let self else { return }
                self.dialStream = nil
                if case .stopped = self.state {
                    if case .success(let (st, _)) = result { st.close() }
                    return
                }
                switch result {
                case .success(let (connectedStream, leftover)):
                    pool.recordDialSuccess(on: socksPort, generation: worker.generation)
                    self.flowLease = pool.beginFlow(on: worker)
                    self.activatePosixStream(connectedStream, leftover: leftover, logActivation: isInitialProbe)
                case .failure(let err):
                    _ = pool.recordDialFailure(on: socksPort, error: err, generation: worker.generation)
                    if isInitialProbe {
                        self.transport.log("[UDP] No udpgw relay on 127.0.0.1:\(self.udpgwPort); using DNS-only UDP (TCP fallback active)")
                    }
                    self.markUnavailable(retrySeconds: 30)
                }
            }

        case .libssh2(let box):
            let session = box.current
            Task { [weak self] in
                guard let self else { return }
                let ch = await session.tunnelTcp(
                    host: "127.0.0.1",
                    port: Int32(self.udpgwPort),
                    originatingHost: "127.0.0.1",
                    originatingPort: Int32(self.udpgwPort)
                ) { [weak self] _, out, _, eof in
                    guard let self else { return }
                    self.queue.async {
                        if let out, !out.isEmpty {
                            self.handleIncomingBytes(out)
                        }
                        if eof {
                            self.handleConnectionDropped()
                        }
                    }
                }
                self.queue.async { [weak self] in
                    guard let self else { return }
                    if case .stopped = self.state {
                        if let ch { Task { await ch.close(); session.unregister(channel: ch) } }
                        return
                    }
                    guard let ch else {
                        if isInitialProbe {
                            self.transport.log("[UDP] No udpgw relay on 127.0.0.1:\(self.udpgwPort); using DNS-only UDP")
                        }
                        self.markUnavailable(retrySeconds: 30)
                        return
                    }
                    self.libsshChannel = ch
                    self.libsshChannelSession = session
                    session.activate(channel: ch)
                    self.state = .active
                    self.startKeepaliveTimer()
                    if isInitialProbe {
                        self.transport.log("[UDP] Remote udpgw detected on 127.0.0.1:\(self.udpgwPort); full UDP relay enabled")
                    }
                }
            }
        }
    }

    private func activatePosixStream(_ connected: PosixStream, leftover: Data, logActivation: Bool) {
        self.stream = connected
        connected.onReadable = { [weak self] s in
            self?.drainPosixStream(s)
        }
        connected.onError = { [weak self] _, _ in
            self?.handleConnectionDropped()
        }
        connected.startSources(enableRead: true, enableWrite: false)
        connected.setReadingEnabled(true)

        // Validate write path immediately with an initial keepalive packet
        let keepalive = UdpgwProtocol.encodeFrame(
            flags: UdpgwProtocol.flagKeepalive,
            connId: 0,
            address: .ipv4(Data([0, 0, 0, 0])),
            port: 0,
            payload: Data()
        )
        guard connected.writeData(keepalive) else {
            handleConnectionDropped()
            return
        }

        state = .active
        startKeepaliveTimer()
        if !leftover.isEmpty {
            handleIncomingBytes(leftover)
        }
        if logActivation {
            transport.log("[UDP] Remote udpgw detected on 127.0.0.1:\(udpgwPort); full UDP relay enabled")
        }
    }

    private func drainPosixStream(_ s: PosixStream) {
        while !s.isClosed {
            let n = scratch.withUnsafeMutableBytes { Darwin.read(s.fd, $0.baseAddress, $0.count) }
            if n > 0 {
                handleIncomingBytes(Data(scratch[..<n]))
            } else if n == 0 {
                handleConnectionDropped()
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                handleConnectionDropped()
                return
            }
        }
    }

    private func handleIncomingBytes(_ data: Data) {
        rxBuffer.append(data)
        let frames = UdpgwProtocol.extractFrames(from: &rxBuffer)
        for frame in frames {
            guard let entry = connIdToSession[frame.connId] else { continue }
            onTraffic(0, UInt64(frame.payload.count))
            let socksReply = UdpgwProtocol.buildSocks5UdpReply(from: frame)
            onUdpReply(socksReply, entry.clientAddr, entry.addrLen)
        }
    }

    /// Queues one frame for the worker. Returns false when it was dropped because too many
    /// bytes already wait (`maxQueuedFrameBytes`), or when there is no connection.
    @discardableResult
    private func sendRawFrame(_ frame: Data) -> Bool {
        if let stream {
            guard Self.admitsFrame(frameBytes: frame.count, queuedBytes: stream.pendingOutboundCount) else {
                onQueueFullDrop()
                return false
            }
            if !stream.writeData(frame) {
                handleConnectionDropped()
                return false
            }
            return true
        }
        if let libsshChannel {
            guard Self.admitsFrame(frameBytes: frame.count, queuedBytes: libsshBytesInFlight) else {
                onQueueFullDrop()
                return false
            }
            libsshBytesInFlight += frame.count
            let size = frame.count
            Task { [weak self] in
                await libsshChannel.send(frame) { sent in
                    self?.queue.async {
                        // A send on a channel that was already replaced says nothing about the
                        // current one.
                        guard let self, self.libsshChannel === libsshChannel else { return }
                        self.libsshBytesInFlight = max(0, self.libsshBytesInFlight - size)
                        if sent != size {
                            self.handleConnectionDropped()
                        }
                    }
                }
            }
            return true
        }
        return false
    }

    private func startKeepaliveTimer() {
        keepaliveTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(15), repeating: .seconds(15))
        timer.setEventHandler { [weak self] in
            guard let self, case .active = self.state else { return }
            let ka = UdpgwProtocol.encodeFrame(
                flags: UdpgwProtocol.flagKeepalive,
                connId: 0,
                address: .ipv4(Data([0, 0, 0, 0])),
                port: 0,
                payload: Data()
            )
            self.sendRawFrame(ka)
        }
        timer.resume()
        keepaliveTimer = timer
    }

    private func handleConnectionDropped() {
        if case .stopped = state { return }
        teardownConnection()
        markUnavailable(retrySeconds: 5)
    }

    private func markUnavailable(retrySeconds: UInt64) {
        if case .stopped = state { return }
        state = .unavailable(untilNs: DispatchTime.now().uptimeNanoseconds &+ retrySeconds * 1_000_000_000)
    }

    private func teardownConnection() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        flowLease?.end()
        flowLease = nil
        dialStream?.close()
        dialStream = nil
        stream?.close()
        stream = nil
        if let ch = libsshChannel {
            let owningSession = libsshChannelSession
            libsshChannel = nil
            libsshChannelSession = nil
            libsshBytesInFlight = 0
            Task {
                await ch.close()
                owningSession?.unregister(channel: ch)
            }
        }
        rxBuffer.removeAll(keepingCapacity: false)
    }

    private func allocateConnId() -> UInt16? {
        for _ in 0..<2048 {
            let candidate = nextConnId
            nextConnId = (nextConnId == UInt16.max) ? 1 : (nextConnId &+ 1)
            if connIdToSession[candidate] == nil {
                return candidate
            }
        }
        return nil
    }

    private func evictStaleSessions(nowNs: UInt64) {
        let idleLimitNs: UInt64 = 60_000_000_000
        for (id, entry) in connIdToSession where nowNs >= entry.lastUsedNs && (nowNs - entry.lastUsedNs) > idleLimitNs {
            connIdToSession.removeValue(forKey: id)
            keyToConnId.removeValue(forKey: entry.key)
        }
        if connIdToSession.count >= 2000 {
            let oldest = connIdToSession.sorted { $0.value.lastUsedNs < $1.value.lastUsedNs }.prefix(256)
            for (id, entry) in oldest {
                connIdToSession.removeValue(forKey: id)
                keyToConnId.removeValue(forKey: entry.key)
            }
        }
    }
}
