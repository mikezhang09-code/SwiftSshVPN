import Foundation
import Darwin

/// Local SOCKS5 server (RFC 1928) backed by `TunnelTransport`:
/// - TCP (`CONNECT`) runs over a multi-queue POSIX `DispatchSource` splice into the OpenSSH `-D` pool (or `CSSH`).
/// - UDP (`UDP ASSOCIATE`) intercepts DNS queries (port 53), serves an ASCII-case-normalized TTL cache,
///   coalesces duplicate in-flight queries, and forwards misses over persistent pipelined DNS-over-TCP connections.
private final class IPv6CapabilityTracker: @unchecked Sendable {
    private enum State {
        case unknown
        case probing
        case supported
        case unsupported(untilNs: UInt64)
    }

    private let lock = NSLock()
    private var state: State = .unknown
    private let retryIntervalNs: UInt64 = 300_000_000_000

    /// Returns `(allowedToDial, isProbe)`. Only one connection probes when state is unknown/expired.
    func beginAttempt() -> (allowed: Bool, isProbe: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        return lock.withLock {
            switch state {
            case .supported:
                return (true, false)
            case .unknown:
                state = .probing
                return (true, true)
            case .probing:
                return (false, false)
            case .unsupported(let untilNs):
                if now >= untilNs {
                    state = .probing
                    return (true, true)
                }
                return (false, false)
            }
        }
    }

    func recordSuccess() {
        lock.withLock {
            state = .supported
        }
    }

    func releaseProbeIfCancelled() {
        lock.withLock {
            if case .probing = state {
                state = .unknown
            }
        }
    }

    func recordFailure(logOnce: () -> Void) {
        let now = DispatchTime.now().uptimeNanoseconds
        let shouldLog: Bool = lock.withLock {
            switch state {
            case .supported:
                return false
            case .unknown, .probing:
                state = .unsupported(untilNs: now &+ retryIntervalNs)
                return true
            case .unsupported:
                state = .unsupported(untilNs: now &+ retryIntervalNs)
                return false
            }
        }
        if shouldLog {
            logOnce()
        }
    }
}

final class Socks5Server: @unchecked Sendable {
    let port: UInt16
    private let transport: TunnelTransport
    private let acceptQueue = DispatchQueue(label: "com.swiftsshvpn.socks5.accept", qos: .userInitiated)
    private let udpQueue = DispatchQueue(label: "com.swiftsshvpn.socks5.udp", qos: .userInitiated)
    private let udpQueueKey = DispatchSpecificKey<UInt8>()

    private var tcpListenFd: Int32 = -1
    private var tcpAcceptSource: DispatchSourceRead?
    private var statsTimer: DispatchSourceTimer?

    private var tcpConnections: [ObjectIdentifier: Socks5TcpConnection] = [:]
    private let lock = NSLock()
    private let ipv6Capability = IPv6CapabilityTracker()
    private let dnsServers: [String]
    private let dnsCache = DnsResponseCache()
    private let dnsPending: DnsPendingQueries
    private let dnsQueryDeadline: TimeInterval
    private let resolverHealth: DnsResolverHealthTracker
    private lazy var dnsTcpPool = DnsTcpPool(
        transport: transport,
        dnsServers: dnsServers,
        resolverHealth: resolverHealth,
        metricsCollector: metricsCollector
    ) { [weak self] message in
        self?.logError(message)
    }

    private var udpFd: Int32 = -1
    private var udpPort: UInt16 = 0
    private var udpReadSource: DispatchSourceRead?
    private let enableUdpRelay: Bool
    private let udpgwPort: UInt16
    private let udpAssociationLifetime: TimeInterval
    private let blockIPv6Dns: Bool
    private let metricsCollector: RuntimeMetricsCollector?
    private var udpgwClient: UdpgwRelayClient?
    private let dnsAssociationLinger: TimeInterval?
    /// Open association relays by hev's address, so udpgw replies leave from the socket hev
    /// connected to. Only touched on `udpQueue`.
    private var relaysByPeer: [Data: UdpAssociationRelay] = [:]

    private var onStatsUpdate: ((Int, UInt64, UInt64) -> Void)?
    private var activeTcpCount: Int = 0
    private var totalBytesSent: UInt64 = 0
    private var totalBytesReceived: UInt64 = 0
    private let udpTrafficShard = TrafficShard()
    private let fallbackTrafficShard = TrafficShard()
    // Per-minute budgets, so failures late in a long session still reach the log. A
    // per-session budget ran out in the first minutes and hid two long outages entirely.
    private var traceLogLimiter = LogRateLimiter(limit: 10, windowSeconds: 60)
    private var errorLogLimiter = LogRateLimiter(limit: 20, windowSeconds: 60)
    private var stopped = false
    private var killSwitchBlocking = false
    private var statsDirty = false

    func setKillSwitchBlocking(_ blocking: Bool, closeActiveFlows: Bool = true) {
        let toClose: [Socks5TcpConnection] = lock.withLock {
            killSwitchBlocking = blocking
            guard blocking, closeActiveFlows else { return [] }
            let active = Array(tcpConnections.values)
            tcpConnections.removeAll()
            activeTcpCount = 0
            statsDirty = true
            return active
        }
        if blocking && closeActiveFlows {
            toClose.forEach { $0.close() }
            udpgwClient?.closeActiveSessions()
            dnsTcpPool.resetConnections()
        }
    }

    private func isKillSwitchBlocking() -> Bool {
        lock.withLock { killSwitchBlocking }
    }

    fileprivate func logTrace(_ message: String) {
        let decision = lock.withLock { traceLogLimiter.admit(now: Date()) }
        if decision.suppressedEarlier > 0 {
            transport.log("[SOCKS5] \(decision.suppressedEarlier) trace line(s) were not logged in the previous minute")
        }
        if decision.log {
            transport.log(message)
        }
    }

    fileprivate func logError(_ message: String) {
        let decision = lock.withLock { errorLogLimiter.admit(now: Date()) }
        if decision.suppressedEarlier > 0 {
            transport.log("[SOCKS5] \(decision.suppressedEarlier) error line(s) were not logged in the previous minute")
        }
        if decision.log {
            transport.log(message)
        }
    }

    init(
        port: UInt16,
        transport: TunnelTransport,
        dnsServers: [String] = ["1.1.1.1", "8.8.8.8"],
        enableUdpRelay: Bool = false,
        udpgwPort: UInt16 = 7300,
        udpAssociationLifetime: TimeInterval? = nil,
        dnsQueryDeadline: TimeInterval = Socks5Server.defaultDnsQueryDeadline,
        dnsPending: DnsPendingQueries = DnsPendingQueries(),
        blockIPv6Dns: Bool = false,
        dnsAssociationLinger: TimeInterval? = Socks5Server.defaultDnsAssociationLinger,
        metricsCollector: RuntimeMetricsCollector? = nil,
        onStatsUpdate: ((Int, UInt64, UInt64) -> Void)? = nil
    ) {
        self.port = port
        self.transport = transport
        let cleanedDns = dnsServers.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let resolvedServers = cleanedDns.isEmpty ? ["1.1.1.1", "8.8.8.8"] : cleanedDns
        self.dnsServers = resolvedServers
        self.resolverHealth = DnsResolverHealthTracker(servers: resolvedServers)
        self.enableUdpRelay = enableUdpRelay
        self.udpgwPort = udpgwPort
        self.udpAssociationLifetime = udpAssociationLifetime
            ?? Self.defaultUdpAssociationLifetime(relaysNonDnsUdp: enableUdpRelay)
        self.dnsQueryDeadline = dnsQueryDeadline
        self.dnsPending = dnsPending
        self.blockIPv6Dns = blockIPv6Dns
        self.dnsAssociationLinger = dnsAssociationLinger
        self.metricsCollector = metricsCollector
        self.onStatsUpdate = onStatsUpdate
        self.udpQueue.setSpecific(key: udpQueueKey, value: 1)
    }

    func start() throws {
        try startUdpRelay()

        let listenFd = try Socks5Dialer.createLoopbackListener(port: port, backlog: 512)
        self.tcpListenFd = listenFd

        let source = DispatchSource.makeReadSource(fileDescriptor: listenFd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPending()
        }
        source.setCancelHandler {
            Darwin.close(listenFd)
        }
        self.tcpAcceptSource = source
        source.resume()

        let timer = DispatchSource.makeTimerSource(queue: acceptQueue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.publishStatsIfNeeded()
        }
        self.statsTimer = timer
        timer.resume()

        transport.log("SOCKS5 + DNS proxy listening on 127.0.0.1:\(port) (UDP relay :\(udpPort))")
    }

    func stop() {
        let conns: [ObjectIdentifier: Socks5TcpConnection] = lock.withLock {
            if stopped { return [:] }
            stopped = true
            let copy = tcpConnections
            tcpConnections.removeAll()
            activeTcpCount = 0
            return copy
        }

        statsTimer?.cancel()
        statsTimer = nil
        tcpAcceptSource?.cancel()
        tcpAcceptSource = nil
        tcpListenFd = -1

        dnsTcpPool.stop()
        dnsPending.failAll()
        udpgwClient?.stop()
        udpgwClient = nil

        udpQueue.async { [weak self] in
            guard let self else { return }
            self.udpReadSource?.cancel()
            self.udpReadSource = nil
            self.udpFd = -1
        }

        for (_, conn) in conns {
            conn.close()
        }
    }

    // MARK: - UDP Relay (Persistent DNS-over-TCP with TTL Cache)

    /// How long one UDP ASSOCIATE stays open before the server closes its control connection.
    ///
    /// hev-socks5-tunnel opens one association per UDP flow (each DNS query from a new source
    /// port) and keeps it, with one of lwIP's 1,024 UDP slots, until the control connection
    /// closes or its 10-minute read-write timeout passes. When the slots run out, lwIP drops
    /// every new UDP flow without a trace, so DNS fails while TCP keeps working. Closing the
    /// control connection ends hev's session and frees the slot. hev only forwards UDP to port
    /// 53, and every forwarded query is answered within `defaultDnsQueryDeadline` (5 s), so
    /// 10 s cuts nothing in use; a later datagram on the same flow simply opens a new
    /// association. Round 6 on the Mac: with 30 s, the DNS flows started during a 20 s
    /// switch outage still filled the table once; 10 s needs three times the rate to fill
    /// it. With the udpgw relay on, SOCKS clients may carry longer UDP flows, so they get
    /// longer.
    static func defaultUdpAssociationLifetime(relaysNonDnsUdp: Bool) -> TimeInterval {
        relaysNonDnsUdp ? 120 : 10
    }

    /// While the kill switch blocks, every DNS query is answered with SERVFAIL after
    /// `killSwitchDnsAnswerDelay` and other UDP is dropped, so an association opened then has
    /// nothing to wait for past that answer.
    /// - Round 7: at the end of a 28 s reconnect under the kill switch, hev held 1,696 UDP
    ///   sockets, most of them associations of DNS retries answered long before. The lifetime
    ///   went from 10 s to 2 s.
    /// - Round 8: 2 s after the kill switch engaged (and closed every open association), hev
    ///   again held 1,894 UDP sockets. The lifetime went to 0.5 s.
    /// - Sprint 8: the SERVFAIL now waits `killSwitchDnsAnswerDelay`, so the lifetime leaves it
    ///   half a second more. The association normally ends sooner, once that answer is sent.
    static let killSwitchUdpAssociationLifetime: TimeInterval = 1.0

    /// How long a DNS query that arrives while the kill switch blocks waits before its SERVFAIL.
    /// Round 8b: answered at once, clients asked again at once from a new port, about 100
    /// queries a second, each a new hev session (9,188 associations for 9,210 SERVFAILs). The
    /// wait slows that loop to one query per asker per half second. If the kill switch lifts
    /// during the wait, the query is forwarded instead.
    static let killSwitchDnsAnswerDelay: TimeInterval = 0.5

    /// How long an association stays open after every DNS query on it has been answered. hev
    /// opens one association per DNS flow and the server used to keep each for its whole
    /// lifetime (10 s); ending it once its answers are out frees hev's socket and lwIP slot at
    /// once. The pause catches a second query sent on the same flow, such as an AAAA query
    /// right after its A query. `nil` keeps associations for their lifetime.
    static let defaultDnsAssociationLinger: TimeInterval = 0.25

    static func udpAssociationLifetime(base: TimeInterval, killSwitchBlocking: Bool) -> TimeInterval {
        killSwitchBlocking ? min(base, killSwitchUdpAssociationLifetime) : base
    }

    /// How long one forwarded DNS query may take, queueing and retries included, before the
    /// client gets SERVFAIL. Without an answer, clients wait for their own timeout and retry
    /// from a new source port, and every retry is a new hev UDP session; after a network
    /// switch those retries filled hev's UDP table.
    static let defaultDnsQueryDeadline: TimeInterval = 5

    /// The shared relay socket. Each association normally gets its own socket
    /// (`openUdpAssociationRelay`); this one serves associations whose socket could not be
    /// made, and replies that arrive after their association closed.
    private func startUdpRelay() throws {
        let (fd, port) = try Self.makeLoopbackUdpSocket(bufferSize: 262_144)
        self.udpFd = fd
        self.udpPort = port

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: udpQueue)
        source.setEventHandler { [weak self] in
            self?.drainUdpSocket()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        self.udpReadSource = source

        if enableUdpRelay {
            let client = UdpgwRelayClient(
                transport: transport,
                udpgwPort: udpgwPort,
                queue: udpQueue,
                onTraffic: { [weak self] sent, received in
                    self?.udpTrafficShard.add(sent: sent, received: received)
                },
                onUdpReply: { [weak self] datagram, addr, addrLen in
                    self?.sendUdpDatagram(datagram, to: UdpClient(addr: addr, addrLen: addrLen, relay: nil))
                },
                onQueueFullDrop: { [weak self] in
                    self?.metricsCollector?.recordUdpRelayQueueDrop()
                }
            )
            self.udpgwClient = client
            client.startProbe()
        }
    }

    /// Receive buffer for the UDP relay, sized for the largest UDP payload, and reused (only
    /// touched on `udpQueue`, where every relay socket is read). It was 4,096 bytes and
    /// allocated on every drain, and a larger datagram was cut short without notice (plan N8).
    private var udpReceiveBuffer = [UInt8](repeating: 0, count: Socks5Server.udpReceiveBufferSize)
    static let udpReceiveBufferSize = 65_536

    /// Reads every waiting datagram from the shared relay socket (`relay == nil`) or from one
    /// association's socket.
    private func drainUdpSocket(relay: UdpAssociationRelay? = nil) {
        while true {
            let fd: Int32
            if let relay {
                guard !relay.closed else { break }
                fd = relay.fd
            } else {
                fd = udpFd
            }
            guard fd >= 0 else { break }
            guard let datagram = Self.receiveDatagram(fd: fd, into: &udpReceiveBuffer) else { break }
            if let relay {
                relay.activity &+= 1
                if relay.peer == nil {
                    let key = Self.peerKey(datagram.addr, datagram.addrLen)
                    relay.peer = key
                    relaysByPeer[key] = relay
                }
            }
            if datagram.truncated {
                metricsCollector?.recordUdpTruncatedDatagram()
                logError("[UDP] dropped a datagram larger than \(udpReceiveBuffer.count) bytes")
                continue
            }
            handleUdpDatagram(
                udpReceiveBuffer[0..<datagram.length],
                from: UdpClient(addr: datagram.addr, addrLen: datagram.addrLen, relay: relay)
            )
        }
    }

    /// Reads one datagram from `fd` into `buffer`. Nil when nothing is waiting or on error.
    /// `truncated` is set when the datagram did not fit (`MSG_TRUNC`).
    static func receiveDatagram(
        fd: Int32,
        into buffer: inout [UInt8]
    ) -> (length: Int, addr: sockaddr_storage, addrLen: socklen_t, truncated: Bool)? {
        var srcAddr = sockaddr_storage()
        while true {
            var msg = msghdr()
            let n: Int = buffer.withUnsafeMutableBytes { raw in
                var iov = iovec(iov_base: raw.baseAddress, iov_len: raw.count)
                return withUnsafeMutablePointer(to: &srcAddr) { addrPtr in
                    withUnsafeMutablePointer(to: &iov) { iovPtr in
                        msg.msg_name = UnsafeMutableRawPointer(addrPtr)
                        msg.msg_namelen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                        msg.msg_iov = iovPtr
                        msg.msg_iovlen = 1
                        return Darwin.recvmsg(fd, &msg, 0)
                    }
                }
            }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { return nil }
            return (n, srcAddr, msg.msg_namelen, (msg.msg_flags & MSG_TRUNC) != 0)
        }
    }

    // MARK: - Association relays

    /// Opens the relay socket for a new UDP association, or returns nil if it cannot be made;
    /// the association then uses the shared relay port, as before Sprint 8.
    fileprivate func openUdpAssociationRelay(onAnswered: @escaping () -> Void) -> UdpAssociationRelay? {
        guard let (fd, port) = try? Self.makeLoopbackUdpSocket(bufferSize: 65_536) else { return nil }
        let relay = UdpAssociationRelay(fd: fd, port: port, onAnswered: onAnswered)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: udpQueue)
        source.setEventHandler { [weak self, weak relay] in
            guard let self, let relay else { return }
            self.drainUdpSocket(relay: relay)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        relay.source = source
        source.resume()
        return relay
    }

    fileprivate func closeUdpAssociationRelay(_ relay: UdpAssociationRelay) {
        udpQueue.async { [weak self] in
            guard !relay.closed else { return }
            relay.closed = true
            relay.onAnswered = nil
            if let peer = relay.peer, let self, self.relaysByPeer[peer] === relay {
                self.relaysByPeer.removeValue(forKey: peer)
            }
            relay.source?.cancel()
            relay.source = nil
        }
    }

    /// Called on `udpQueue` once a DNS query that arrived on `relay` has had its answer sent
    /// (or will get none). Ends the association after `dnsAssociationLinger` if nothing else
    /// arrived on it by then.
    private func dnsQueryFinished(on relay: UdpAssociationRelay) {
        guard !relay.closed else { return }
        relay.unansweredDnsQueries = max(0, relay.unansweredDnsQueries - 1)
        guard let linger = dnsAssociationLinger,
              relay.unansweredDnsQueries == 0,
              !relay.carriesOtherUdp else { return }
        let mark = relay.activity
        udpQueue.asyncAfter(deadline: .now() + linger) { [weak self, weak relay] in
            guard let self, let relay,
                  !relay.closed,
                  relay.activity == mark,
                  relay.unansweredDnsQueries == 0,
                  !relay.carriesOtherUdp,
                  let end = relay.onAnswered else { return }
            relay.onAnswered = nil
            self.metricsCollector?.recordUdpAssociationEndedAfterAnswer()
            end()
        }
    }

    static func peerKey(_ addr: sockaddr_storage, _ len: socklen_t) -> Data {
        var copy = addr
        return withUnsafeBytes(of: &copy) { Data($0.prefix(Int(len))) }
    }

    /// A UDP socket bound to an ephemeral port on 127.0.0.1, non-blocking.
    static func makeLoopbackUdpSocket(bufferSize: Int32) throws -> (fd: Int32, port: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "Socks5Server", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create UDP relay socket"])
        }
        _ = Darwin.fcntl(fd, F_SETFL, Darwin.fcntl(fd, F_GETFL) | O_NONBLOCK)
        var buf = bufferSize
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "Socks5Server", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to bind UDP relay socket"])
        }
        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "Socks5Server", code: 4, userInfo: [NSLocalizedDescriptionKey: "getsockname failed on UDP relay"])
        }
        return (fd, UInt16(bigEndian: boundAddr.sin_port))
    }

    private func handleUdpDatagram(_ b: ArraySlice<UInt8>, from client: UdpClient) {
        let clientAddr = client.addr
        let addrLen = client.addrLen
        let base = b.startIndex
        guard b.count >= 10, b[base] == 0, b[base + 1] == 0, b[base + 2] == 0 else { return }

        let atyp = b[base + 3]
        let dstHost: String
        let udpgwAddr: UdpgwAddress?
        let offset: Int
        switch atyp {
        case 0x01:
            guard b.count >= 10 else { return }
            dstHost = "\(b[base + 4]).\(b[base + 5]).\(b[base + 6]).\(b[base + 7])"
            udpgwAddr = .ipv4(Data(b[(base + 4)..<(base + 8)]))
            offset = base + 8
        case 0x03:
            guard b.count >= 5 else { return }
            let dlen = Int(b[base + 4])
            guard b.count >= 5 + dlen + 2 else { return }
            dstHost = String(bytes: b[(base + 5)..<(base + 5 + dlen)], encoding: .utf8) ?? ""
            udpgwAddr = nil
            offset = base + 5 + dlen
        case 0x04:
            guard b.count >= 22 else { return }
            let parts = (0..<8).map { i in String(format: "%02x%02x", b[base + 4 + i * 2], b[base + 4 + i * 2 + 1]) }
            dstHost = parts.joined(separator: ":")
            udpgwAddr = .ipv6(Data(b[(base + 4)..<(base + 20)]))
            offset = base + 20
        default:
            return
        }

        let dstPort = Int(b[offset]) << 8 | Int(b[offset + 1])
        let headerEnd = offset + 2
        if dstPort != 53 {
            // Forward non-DNS UDP only if full UDP relay is enabled AND remote udpgw was detected;
            // otherwise drop silently so QUIC/HTTP3 falls back quickly to TCP.
            if !isKillSwitchBlocking(),
               (1...65535).contains(dstPort),
               headerEnd < b.endIndex,
               let udpgwAddr,
               let udpgwClient {
                client.relay?.carriesOtherUdp = true
                udpgwClient.forward(
                    address: udpgwAddr,
                    dstPort: UInt16(dstPort),
                    payload: Data(b[headerEnd..<b.endIndex]),
                    from: clientAddr,
                    addrLen: addrLen
                )
            } else {
                metricsCollector?.recordUdpNonDnsDropped()
            }
            return
        }
        guard !dstHost.isEmpty, headerEnd < b.endIndex else { return }

        let header = Data(b[base..<headerEnd])
        let dnsQuery = Data(b[headerEnd..<b.endIndex])
        // Every path below sends this query exactly one answer, or calls `dnsQueryFinished`.
        client.relay?.unansweredDnsQueries += 1

        if isKillSwitchBlocking() {
            // See `killSwitchDnsAnswerDelay`.
            udpQueue.asyncAfter(deadline: .now() + Self.killSwitchDnsAnswerDelay) { [weak self] in
                guard let self else { return }
                if self.isKillSwitchBlocking() {
                    self.metricsCollector?.recordDnsPolicyBlock()
                    self.metricsCollector?.recordDnsKillSwitchAnswer()
                    self.sendDnsError(rcode: 2, for: dnsQuery, header: header, to: client)
                } else {
                    self.answerDnsQuery(dnsQuery, header: header, dstHost: dstHost, client: client)
                }
            }
            return
        }
        answerDnsQuery(dnsQuery, header: header, dstHost: dstHost, client: client)
    }

    /// Answers one DNS query from the cache or the resolver, outside the kill switch.
    private func answerDnsQuery(_ dnsQuery: Data, header: Data, dstHost: String, client: UdpClient) {
        if blockIPv6Dns, DnsResponseCache.questionType(from: dnsQuery) == 28 {
            metricsCollector?.recordDnsPolicyBlock()
            sendDnsError(rcode: 0, for: dnsQuery, header: header, to: client)
            return
        }

        if let cached = dnsCache.lookup(query: dnsQuery) {
            metricsCollector?.recordDnsQuery(cacheHit: true)
            sendDnsReply(cached, for: dnsQuery, header: header, to: client)
            return
        }

        metricsCollector?.recordDnsQuery(cacheHit: false)
        let hintedHost = Self.resolvePublicDnsHost(dstHost, fallbackPrimary: dnsServers.first ?? "1.1.1.1")
        let upstreamDnsHost = resolverHealth.selectResolver(preferredHint: hintedHost, excluding: nil) ?? hintedHost

        let joined = dnsPending.join(query: dnsQuery) { [weak self] response in
            guard let self else { return }
            guard var reply = response else {
                // No answer within the deadline: say so, so the client does not wait out its
                // own timeout and retry from a new port.
                self.metricsCollector?.recordDnsServfail()
                self.sendDnsError(rcode: 2, for: dnsQuery, header: header, to: client)
                return
            }
            if reply.count >= 2 && dnsQuery.count >= 2 {
                reply[0] = dnsQuery[0]
                reply[1] = dnsQuery[1]
            }
            self.sendDnsReply(reply, for: dnsQuery, header: header, to: client)
        }

        switch joined {
        case .forward(let token):
            udpTrafficShard.add(sent: UInt64(dnsQuery.count), received: 0)
            logTrace("[DNS] query \(dstHost):53 -> \(upstreamDnsHost):53 (\(dnsQuery.count)B)")
            let deadline = DispatchTime.now() + dnsQueryDeadline
            udpQueue.asyncAfter(deadline: deadline) { [weak self] in
                guard let self else { return }
                if self.dnsPending.fail(query: dnsQuery, token: token) > 0 {
                    self.metricsCollector?.recordDnsDeadlineExpired()
                    self.logError("[DNS] no answer from \(upstreamDnsHost):53 within \(Int(self.dnsQueryDeadline * 1000))ms; answering SERVFAIL")
                }
            }
            forwardDnsOverTcp(host: upstreamDnsHost, query: dnsQuery, token: token, deadline: deadline)
        case .joined:
            break
        case .overloaded:
            metricsCollector?.recordDnsOverload()
            metricsCollector?.recordDnsServfail()
            sendDnsError(rcode: 2, for: dnsQuery, header: header, to: client)
        case .invalid:
            if let relay = client.relay { dnsQueryFinished(on: relay) }
            return
        }
    }

    /// Sends an upstream answer to one client, truncated to the client's UDP limit.
    private func sendDnsReply(_ reply: Data, for query: Data, header: Data, to client: UdpClient) {
        let fitted = DnsResponseCache.fittedForUdp(reply, query: query)
        if fitted.truncated {
            metricsCollector?.recordDnsTruncatedReply()
            logTrace("[DNS] reply of \(reply.count)B is over the client's \(DnsResponseCache.udpPayloadLimit(forQuery: query))B limit; sent truncated so it asks again over TCP")
        }
        var datagram = Data(capacity: header.count + fitted.reply.count)
        datagram.append(header)
        datagram.append(fitted.reply)
        sendUdpDatagram(datagram, to: client, answersDnsQuery: true)
    }

    /// Answers `query` with an empty reply carrying `rcode` (2 = SERVFAIL, 0 = no records).
    private func sendDnsError(rcode: UInt8, for query: Data, header: Data, to client: UdpClient) {
        guard let body = DnsResponseCache.buildErrorResponse(from: query, rcode: rcode) else {
            if let relay = client.relay {
                udpQueue.async { [weak self] in self?.dnsQueryFinished(on: relay) }
            }
            return
        }
        var datagram = Data(capacity: header.count + body.count)
        datagram.append(header)
        datagram.append(body)
        sendUdpDatagram(datagram, to: client, answersDnsQuery: true)
    }

    static func resolvePublicDnsHost(_ host: String, fallbackPrimary: String = "1.1.1.1") -> String {
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            let ip = UInt32(bigEndian: addr4.s_addr)
            let b0 = (ip >> 24) & 0xff
            let b1 = (ip >> 16) & 0xff
            // Redirect loopback, RFC1918, link-local, and CGNAT (e.g. Tailscale 100.64/10, hotspot 172.20.10.1)
            // to the primary public DNS since the remote VPS cannot reach local/private resolvers.
            let isPrivate = (b0 == 0)
                || (b0 == 10)
                || (b0 == 127)
                || (b0 == 172 && (16...31).contains(b1))
                || (b0 == 192 && b1 == 168)
                || (b0 == 169 && b1 == 254)
                || (b0 == 100 && (64...127).contains(b1))
                || (b0 == 198 && (b1 == 18 || b1 == 19))
            return isPrivate ? fallbackPrimary : host
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            let isAllZero = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
            let isLinkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
            let isUniqueLocal = (bytes[0] & 0xfe) == 0xfc
            return (isAllZero || isLoopback || isLinkLocal || isUniqueLocal) ? fallbackPrimary : host
        }

        return fallbackPrimary
    }

    private func forwardDnsOverTcp(host: String, query: Data, token: UInt64, deadline: DispatchTime) {
        switch transport {
        case .openSsh:
            dnsTcpPool.query(host: host, query: query, deadline: deadline) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let response):
                    self.finishDns(response, query: query)
                case .failure(let cause):
                    switch cause {
                    case .overloaded: self.metricsCollector?.recordDnsOverload()
                    case .cancelled: self.metricsCollector?.recordDnsCancelled()
                    default: break
                    }
                    self.dnsPending.fail(query: query, token: token)
                }
            }

        case .libssh2(let box):
            let session = box.current
            Task { [weak self] in
                guard let self else { return }
                await self.forwardDnsOverLibssh2(session: session, host: host, query: query, token: token)
            }
        }
    }

    private func forwardDnsOverLibssh2(session: SocketSession, host: String, query: Data, token: UInt64) async {
        var tcpPayload = Data(capacity: 2 + query.count)
        var lenBE = UInt16(query.count).bigEndian
        tcpPayload.append(Data(bytes: &lenBE, count: 2))
        tcpPayload.append(query)

        let state = DnsRelayState()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if state.markFailedIfIncomplete() {
                self?.dnsPending.fail(query: query, token: token)
            }
        }

        let ch = await session.tunnelTcp(
            host: host,
            port: 53,
            originatingHost: "127.0.0.1",
            originatingPort: Int32(udpPort)
        ) { [weak self] channel, out, _, eof in
            guard let self else { return }
            if let out, !out.isEmpty, let response = state.appendAndExtract(out) {
                timeoutTask.cancel()
                self.finishDns(response, query: query)
                await channel.close()
                session.unregister(channel: channel)
                return
            }
            if eof {
                timeoutTask.cancel()
                if state.markFailedIfIncomplete() {
                    self.dnsPending.fail(query: query, token: token)
                }
                session.unregister(channel: channel)
            }
        }

        guard let ch else {
            timeoutTask.cancel()
            if state.markFailedIfIncomplete() {
                dnsPending.fail(query: query, token: token)
            }
            let err = await session.lastErrorMessage()
            transport.log("DNS-over-TCP direct-tcpip failed for \(host):53: \(err)")
            return
        }

        session.activate(channel: ch)
        await ch.send(tcpPayload) { [weak self] sent in
            if sent != tcpPayload.count {
                timeoutTask.cancel()
                if state.markFailedIfIncomplete() {
                    self?.dnsPending.fail(query: query, token: token)
                }
                session.unregister(channel: ch)
                Task { await ch.close() }
            }
        }
    }

    private func finishDns(_ response: Data, query: Data) {
        dnsCache.store(query: query, response: response)
        udpTrafficShard.add(sent: 0, received: UInt64(response.count))
        dnsPending.resolve(query: query, response: response)
    }

    /// Sends a datagram to hev from the socket of the client's association (hev's socket is
    /// connected to it and drops anything else). Once the association has closed, it goes out
    /// on the shared socket, as before Sprint 8.
    private func sendUdpDatagram(_ data: Data, to client: UdpClient, answersDnsQuery: Bool = false) {
        let sendBlock: () -> Void = { [weak self] in
            guard let self else { return }
            var fd = self.udpFd
            if let relay = client.relay ?? self.relaysByPeer[Self.peerKey(client.addr, client.addrLen)],
               !relay.closed {
                fd = relay.fd
            }
            guard fd >= 0 else { return }
            var copy = client.addr
            let addrLen = client.addrLen
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                withUnsafePointer(to: &copy) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = Darwin.sendto(fd, base, data.count, 0, $0, addrLen)
                    }
                }
            }
            if answersDnsQuery, let relay = client.relay {
                self.dnsQueryFinished(on: relay)
            }
        }

        if DispatchQueue.getSpecific(key: udpQueueKey) != nil {
            sendBlock()
        } else {
            udpQueue.async(execute: sendBlock)
        }
    }

    // MARK: - TCP Connection Acceptance

    private func acceptPending() {
        while tcpListenFd >= 0 {
            var addr = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFd = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(tcpListenFd, $0, &len)
                }
            }
            if clientFd < 0 {
                if errno == EINTR { continue }
                break
            }

            let workerQueue = ProxyWorkerPool.nextQueue()
            let tcpConn = Socks5TcpConnection(
                clientFd: clientFd,
                transport: transport,
                localPort: port,
                udpRelayPort: udpPort,
                udpAssociationLifetime: udpAssociationLifetime,
                queue: workerQueue,
                ipv6Capability: ipv6Capability,
                isKillSwitchBlocking: { [weak self] in self?.isKillSwitchBlocking() ?? true },
                openUdpRelay: { [weak self] onAnswered in self?.openUdpAssociationRelay(onAnswered: onAnswered) },
                closeUdpRelay: { [weak self] relay in
                    if let self {
                        self.closeUdpAssociationRelay(relay)
                    } else {
                        relay.source?.cancel()
                    }
                },
                onTrace: { [weak self] message in self?.logTrace(message) },
                onErrorLog: { [weak self] message in self?.logError(message) },
                metricsCollector: metricsCollector,
                onTcpConnectStart: { [weak self] in
                    guard let self else { return }
                    self.lock.withLock {
                        self.activeTcpCount += 1
                        self.statsDirty = true
                    }
                },
                onTraffic: { [weak self] sent, received in
                    self?.addTraffic(on: workerQueue, sent: sent, received: received)
                },
                onClose: { [weak self] closed, wasActiveTcp in
                    guard let self else { return }
                    self.lock.withLock {
                        self.tcpConnections.removeValue(forKey: ObjectIdentifier(closed))
                        if wasActiveTcp {
                            self.activeTcpCount = max(0, self.activeTcpCount - 1)
                        }
                        self.statsDirty = true
                    }
                }
            )
            let id = ObjectIdentifier(tcpConn)
            let added = lock.withLock {
                guard !stopped, tcpConnections[id] == nil else { return false }
                tcpConnections[id] = tcpConn
                return true
            }
            guard added else {
                Darwin.close(clientFd)
                continue
            }
            workerQueue.async {
                tcpConn.start()
            }
        }
    }

    // MARK: - Traffic Accounting (sharded per worker queue, aggregated at 4 Hz)

    func addTraffic(on queue: DispatchQueue? = nil, sent: UInt64, received: UInt64) {
        if let queue, let shard = ProxyWorkerPool.trafficShard(for: queue) {
            shard.add(sent: sent, received: received)
        } else {
            fallbackTrafficShard.add(sent: sent, received: received)
        }
    }

    private func publishStatsIfNeeded() {
        var deltaSent: UInt64 = 0
        var deltaReceived: UInt64 = 0
        for shard in ProxyWorkerPool.allShards {
            let d = shard.drain()
            deltaSent &+= d.sent
            deltaReceived &+= d.received
        }
        let u = udpTrafficShard.drain()
        deltaSent &+= u.sent
        deltaReceived &+= u.received
        if u.sent > 0 || u.received > 0 {
            metricsCollector?.addUdpBytes(sent: u.sent, received: u.received)
        }
        metricsCollector?.updateDnsResolverSnapshots(resolverHealth.snapshots())
        let pendingDns = dnsPending.snapshot()
        metricsCollector?.updateDnsPending(questions: pendingDns.questions, oldestWaitMs: pendingDns.oldestWaitMs)
        let f = fallbackTrafficShard.drain()
        deltaSent &+= f.sent
        deltaReceived &+= f.received

        let snapshot: (Int, UInt64, UInt64)? = lock.withLock {
            totalBytesSent &+= deltaSent
            totalBytesReceived &+= deltaReceived
            guard statsDirty || deltaSent > 0 || deltaReceived > 0 else { return nil }
            statsDirty = false
            return (activeTcpCount, totalBytesSent, totalBytesReceived)
        }
        if let snapshot {
            onStatsUpdate?(snapshot.0, snapshot.1, snapshot.2)
        }
    }
}

// MARK: - Persistent Pipelined DNS-over-TCP Pool (RFC 7766)

final class DnsResolverHealthTracker: @unchecked Sendable {
    static let failureQuarantineThreshold = 2
    static let quarantineSeconds: TimeInterval = 20

    private struct Stat {
        var queries: UInt64 = 0
        var failures: UInt64 = 0
        var consecutiveFailures: Int = 0
        var quarantinedUntil: Date?
        var ewmaLatencyMs: Double = 0
        var hasLatencySample = false
    }

    private let lock = NSLock()
    private let orderedServers: [String]
    private var stats: [String: Stat] = [:]

    init(servers: [String]) {
        let cleaned = servers.isEmpty ? ["1.1.1.1", "8.8.8.8"] : servers
        self.orderedServers = cleaned
        for s in cleaned {
            stats[s] = Stat()
        }
    }

    func selectResolver(preferredHint: String?, excluding excluded: String?, now: Date = Date()) -> String? {
        lock.withLock {
            var pool = orderedServers
            if let preferredHint, !preferredHint.isEmpty, !pool.contains(preferredHint) {
                pool.insert(preferredHint, at: 0)
                if stats[preferredHint] == nil {
                    stats[preferredHint] = Stat()
                }
            }
            let candidates = pool.filter { $0 != excluded }
            guard !candidates.isEmpty else { return nil }

            let healthy = candidates.filter { server in
                guard let st = stats[server], let until = st.quarantinedUntil else { return true }
                return now >= until
            }
            let usable = healthy.isEmpty ? candidates : healthy

            return usable.min { lhs, rhs in
                let ls = stats[lhs] ?? Stat()
                let rs = stats[rhs] ?? Stat()
                if ls.consecutiveFailures != rs.consecutiveFailures {
                    return ls.consecutiveFailures < rs.consecutiveFailures
                }
                if ls.hasLatencySample && rs.hasLatencySample && abs(ls.ewmaLatencyMs - rs.ewmaLatencyMs) > 5.0 {
                    return ls.ewmaLatencyMs < rs.ewmaLatencyMs
                }
                return (pool.firstIndex(of: lhs) ?? 0) < (pool.firstIndex(of: rhs) ?? 0)
            }
        }
    }

    func recordSuccess(server: String, latencyMs: Double) {
        lock.withLock {
            var st = stats[server] ?? Stat()
            st.queries &+= 1
            st.consecutiveFailures = 0
            st.quarantinedUntil = nil
            let clampedLatency = max(0.1, latencyMs)
            st.ewmaLatencyMs = st.hasLatencySample
                ? (st.ewmaLatencyMs * 0.7 + clampedLatency * 0.3)
                : clampedLatency
            st.hasLatencySample = true
            stats[server] = st
        }
    }

    func recordFailure(server: String, now: Date = Date()) {
        lock.withLock {
            var st = stats[server] ?? Stat()
            st.queries &+= 1
            st.failures &+= 1
            st.consecutiveFailures += 1
            if st.consecutiveFailures >= Self.failureQuarantineThreshold {
                st.quarantinedUntil = now.addingTimeInterval(Self.quarantineSeconds)
            }
            stats[server] = st
        }
    }

    func snapshots() -> [DnsResolverMetricSnapshot] {
        lock.withLock {
            orderedServers.map { server in
                let st = stats[server] ?? Stat()
                return DnsResolverMetricSnapshot(
                    server: server,
                    queries: st.queries,
                    failures: st.failures,
                    consecutiveFailures: st.consecutiveFailures,
                    ewmaLatencyMs: st.ewmaLatencyMs
                )
            }
        }
    }
}

/// Why a forwarded DNS query got no answer. Only a resolver that timed out or whose
/// connection failed counts against that resolver's health; local cancellation and the
/// forwarder's own limits say nothing about it.
enum DnsFailureCause: Error, Equatable {
    /// Stopped locally: the server is stopping, or the kill switch reset DNS connections.
    case cancelled
    /// Refused by the forwarder's limits.
    case overloaded
    /// The resolver did not answer in time.
    case timedOut
    /// The connection to the resolver failed (dial, EOF, write or read error).
    case upstreamFailed
    /// No SSH worker can carry the query.
    case noWorker
    /// The packet is not a usable query.
    case invalidQuery

    var isRetryable: Bool { self == .timedOut || self == .upstreamFailed }
    var countsAgainstResolver: Bool { isRetryable }
}

/// Limits of the DNS-over-TCP pool.
enum DnsTcpPoolLimits {
    /// Connections to one resolver. A retry that avoids a worker never adds a third.
    static let maxConnectionsPerHost = 2
    /// Queries on the least-loaded connection before a second one is opened.
    static let maxInFlightBeforeScale = 4
    /// Queries one connection may hold, queued before it is ready or in flight. Beyond this
    /// the pool answers `overloaded` at once instead of queueing without limit.
    static let maxQueriesPerConnection = 64
    /// Connections across all resolvers. Clients can name any public resolver, and each
    /// gets its own pool entry.
    static let maxConnectionsTotal = 6
    /// Attempts per query, the first included.
    static let maxAttempts = 3
}

private final class DnsTcpPool: @unchecked Sendable {
    private typealias Limits = DnsTcpPoolLimits

    private let transport: TunnelTransport
    private let dnsServers: [String]
    private let resolverHealth: DnsResolverHealthTracker
    private let metricsCollector: RuntimeMetricsCollector?
    private let onTrace: (String) -> Void
    private let queue = DispatchQueue(label: "com.swiftsshvpn.dns.tcp", qos: .userInitiated)
    private var pools: [String: [DnsTcpConnection]] = [:]
    private var stopped = false

    init(
        transport: TunnelTransport,
        dnsServers: [String],
        resolverHealth: DnsResolverHealthTracker,
        metricsCollector: RuntimeMetricsCollector?,
        onTrace: @escaping (String) -> Void
    ) {
        self.transport = transport
        self.dnsServers = dnsServers.isEmpty ? ["1.1.1.1", "8.8.8.8"] : dnsServers
        self.resolverHealth = resolverHealth
        self.metricsCollector = metricsCollector
        self.onTrace = onTrace
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            for (_, list) in self.pools {
                for conn in list {
                    conn.close(reason: "stopped", cause: .cancelled)
                }
            }
            self.pools.removeAll()
        }
    }

    func resetConnections() {
        queue.async { [weak self] in
            guard let self else { return }
            for (_, list) in self.pools {
                for conn in list {
                    conn.close(reason: "kill switch blocking", cause: .cancelled)
                }
            }
            self.pools.removeAll()
        }
    }

    private func openConnectionCount() -> Int {
        pools.values.reduce(0) { total, list in total + list.filter { !$0.isClosed }.count }
    }

    /// Forwards `query` to `host` over DNS-over-TCP through an SSH worker. Retries a timeout
    /// or failed connection on another resolver and worker while `deadline` allows.
    func query(
        host: String,
        query: Data,
        deadline: DispatchTime,
        excludingPort: UInt16? = nil,
        attempt: Int = 0,
        completion: @escaping (Result<Data, DnsFailureCause>) -> Void
    ) {
        queue.async { [weak self] in
            guard let self, !self.stopped else {
                completion(.failure(.cancelled))
                return
            }
            guard case .openSsh(let pool, _) = self.transport else {
                completion(.failure(.noWorker))
                return
            }
            guard DispatchTime.now() < deadline else {
                completion(.failure(.timedOut))
                return
            }

            var list = (self.pools[host] ?? []).filter { conn in
                if conn.isClosed { return false }
                if conn.isStaleIdle {
                    conn.close(reason: "idle refresh", cause: .cancelled)
                    return false
                }
                return true
            }
            self.pools[host] = list.isEmpty ? nil : list

            let candidates = list.filter { conn in
                guard let excludingPort else { return true }
                return conn.socksPort != excludingPort
            }
            let canOpen = list.count < Limits.maxConnectionsPerHost
                && self.openConnectionCount() < Limits.maxConnectionsTotal

            let conn: DnsTcpConnection
            if let leastLoaded = candidates.min(by: { $0.activeQueryCount < $1.activeQueryCount }),
               leastLoaded.activeQueryCount < Limits.maxInFlightBeforeScale || !canOpen {
                guard leastLoaded.activeQueryCount < Limits.maxQueriesPerConnection else {
                    completion(.failure(.overloaded))
                    return
                }
                conn = leastLoaded
            } else if canOpen {
                guard let worker = pool.dnsWorker(excluding: excludingPort) else {
                    completion(.failure(.noWorker))
                    return
                }
                let created = DnsTcpConnection(host: host, worker: worker, pool: pool, queue: self.queue, onTrace: self.onTrace) { [weak self] failed in
                    guard let self else { return }
                    self.pools[host]?.removeAll { $0 === failed }
                    if self.pools[host]?.isEmpty == true { self.pools[host] = nil }
                }
                created.start()
                list.append(created)
                self.pools[host] = list
                conn = created
            } else {
                // Every connection to this resolver is on the worker being avoided, and no
                // other may be opened.
                completion(.failure(.overloaded))
                return
            }

            let startNs = DispatchTime.now().uptimeNanoseconds
            let usedWorkerPort = conn.socksPort
            conn.enqueue(query: query) { [weak self] result in
                guard let self else {
                    completion(.failure(.cancelled))
                    return
                }
                switch result {
                case .success(let response):
                    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
                    self.resolverHealth.recordSuccess(server: host, latencyMs: elapsedMs)
                    completion(.success(response))
                case .failure(let cause):
                    if cause.countsAgainstResolver {
                        self.resolverHealth.recordFailure(server: host)
                    }
                    if cause == .timedOut {
                        self.metricsCollector?.recordDnsTimeout()
                    } else if cause == .upstreamFailed {
                        self.metricsCollector?.recordDnsUpstreamFailure()
                    }
                    if conn.isClosed {
                        self.pools[host]?.removeAll { $0 === conn }
                        if self.pools[host]?.isEmpty == true { self.pools[host] = nil }
                    }
                    guard !self.stopped else {
                        completion(.failure(.cancelled))
                        return
                    }
                    if cause.isRetryable && attempt + 1 < Limits.maxAttempts && DispatchTime.now() < deadline {
                        self.metricsCollector?.recordDnsRetry()
                        let fallbackHost = self.resolverHealth.selectResolver(preferredHint: nil, excluding: host)
                            ?? self.dnsServers.first(where: { $0 != host })
                            ?? (host == "1.1.1.1" ? "8.8.8.8" : "1.1.1.1")
                        self.query(
                            host: fallbackHost,
                            query: query,
                            deadline: deadline,
                            excludingPort: usedWorkerPort,
                            attempt: attempt + 1,
                            completion: completion
                        )
                    } else {
                        completion(.failure(cause))
                    }
                }
            }
        }
    }
}

private enum DnsQueryResult {
    case success(Data)
    case failure(DnsFailureCause)
}

private final class DnsTcpConnection: @unchecked Sendable {
    private struct InFlightQuery {
        let origTx0: UInt8
        let origTx1: UInt8
        let timeoutTimer: DispatchSourceTimer
        let completion: (DnsQueryResult) -> Void
    }

    private struct QueuedQuery {
        let query: Data
        let completion: (DnsQueryResult) -> Void
    }

    private let host: String
    let worker: PoolWorker
    var socksPort: UInt16 { worker.port }
    private let pool: OpenSshPortPool
    private let queue: DispatchQueue
    private let onTrace: (String) -> Void
    private let onDead: (DnsTcpConnection) -> Void
    private var flowLease: PoolFlowLease?

    private var stream: PosixStream?
    private var dialStream: PosixStream?
    private var ready = false
    private(set) var isClosed = false

    private var nextTxId: UInt16 = 1
    private var pendingBeforeReady: [QueuedQuery] = []
    private var inFlight: [UInt16: InFlightQuery] = [:]
    private var rxBuffer: [UInt8] = []
    private var rxOffset = 0
    private var rxScratch = [UInt8](repeating: 0, count: 16384)
    private var lastActivityNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var lastRxNs: UInt64 = DispatchTime.now().uptimeNanoseconds

    var activeQueryCount: Int {
        pendingBeforeReady.count + inFlight.count
    }

    var isStaleIdle: Bool {
        guard ready, activeQueryCount == 0 else { return false }
        let now = DispatchTime.now().uptimeNanoseconds
        return (now &- lastActivityNs) >= 20_000_000_000
    }

    init(
        host: String,
        worker: PoolWorker,
        pool: OpenSshPortPool,
        queue: DispatchQueue,
        onTrace: @escaping (String) -> Void,
        onDead: @escaping (DnsTcpConnection) -> Void
    ) {
        self.host = host
        self.worker = worker
        self.pool = pool
        self.queue = queue
        self.onTrace = onTrace
        self.onDead = onDead
    }

    func start() {
        // Counts the dial in progress as load on the worker.
        flowLease = pool.beginFlow(on: worker)
        dialStream = Socks5Dialer.dialPosix(
            to: host,
            port: 53,
            viaSocksPort: socksPort,
            queue: queue,
            timeoutSeconds: 3.5
        ) { [weak self] result in
            guard let self else { return }
            self.dialStream = nil
            guard !self.isClosed else {
                if case .success(let (s, _)) = result { s.close() }
                return
            }
            switch result {
            case .success(let (connected, leftover)):
                self.ready = true
                self.pool.recordDialSuccess(on: self.socksPort, generation: self.worker.generation)
                let now = DispatchTime.now().uptimeNanoseconds
                self.lastActivityNs = now
                self.lastRxNs = now
                self.stream = connected
                connected.onReadable = { [weak self] s in
                    self?.readResponses(from: s)
                }
                connected.onError = { [weak self] _, _ in
                    self?.close(reason: "DNS TCP upstream error")
                }
                connected.setReadingEnabled(true)
                if !leftover.isEmpty {
                    self.rxBuffer.append(contentsOf: leftover)
                    self.drainFrames()
                }
                let queued = self.pendingBeforeReady
                self.pendingBeforeReady.removeAll()
                for item in queued {
                    self.sendNow(query: item.query, completion: item.completion)
                }

            case .failure(let err):
                _ = self.pool.recordDialFailure(on: self.socksPort, error: err, generation: self.worker.generation)
                self.onTrace("[DNS] dial \(self.host):53 failed: \(err.localizedDescription)")
                self.close(reason: err.localizedDescription, cause: .upstreamFailed)
            }
        }
    }

    func enqueue(query: Data, completion: @escaping (DnsQueryResult) -> Void) {
        guard !isClosed else {
            completion(.failure(.upstreamFailed))
            return
        }
        guard query.count >= 2 else {
            completion(.failure(.invalidQuery))
            return
        }
        if !ready {
            pendingBeforeReady.append(QueuedQuery(query: query, completion: completion))
        } else {
            sendNow(query: query, completion: completion)
        }
    }

    private func sendNow(query: Data, completion: @escaping (DnsQueryResult) -> Void) {
        guard !isClosed, let stream else {
            completion(.failure(.upstreamFailed))
            return
        }

        let wireId = allocateWireTxId()
        lastActivityNs = DispatchTime.now().uptimeNanoseconds
        var frame = Data(capacity: 2 + query.count)
        let len = UInt16(query.count)
        frame.append(UInt8(len >> 8))
        frame.append(UInt8(len & 0xff))
        frame.append(UInt8(wireId >> 8))
        frame.append(UInt8(wireId & 0xff))
        frame.append(query[2...])

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(2500))
        timer.setEventHandler { [weak self] in
            guard let self, let item = self.inFlight.removeValue(forKey: wireId) else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            let quietForNs = now &- self.lastRxNs
            item.completion(.failure(.timedOut))
            if quietForNs >= 2_500_000_000 {
                // A silent DNS connection is as consistent with a slow resolver as with a dead
                // worker, so it only counts against the worker when another signal agrees.
                let attributed = self.pool.recordDnsStall(on: self.socksPort, generation: self.worker.generation)
                if !attributed {
                    self.onTrace("[DNS] \(self.host):53 silent for \(quietForNs / 1_000_000)ms on worker \(self.socksPort); treating as resolver delay")
                }
                self.close(reason: "DNS TCP stalled (\(quietForNs / 1_000_000)ms without upstream rx)", cause: .timedOut)
            } else {
                self.onTrace("[DNS] query \(wireId) on \(self.host):53 timed out after 2500ms (conn active); failing over")
            }
        }
        timer.resume()

        inFlight[wireId] = InFlightQuery(
            origTx0: query[0],
            origTx1: query[1],
            timeoutTimer: timer,
            completion: completion
        )

        if !stream.writeData(frame) {
            close(reason: "DNS TCP write failed")
        }
    }

    private func allocateWireTxId() -> UInt16 {
        for _ in 0..<65535 {
            let candidate = nextTxId
            nextTxId = nextTxId == UInt16.max ? 1 : (nextTxId &+ 1)
            if inFlight[candidate] == nil {
                return candidate
            }
        }
        return nextTxId
    }

    private func readResponses(from s: PosixStream) {
        while !isClosed {
            let n = Darwin.recv(s.fd, &rxScratch, rxScratch.count, 0)
            if n > 0 {
                let now = DispatchTime.now().uptimeNanoseconds
                lastActivityNs = now
                lastRxNs = now
                pool.recordUpstreamProgress(on: socksPort, generation: worker.generation)
                flowLease?.noteUpstreamBytes()
                rxBuffer.append(contentsOf: rxScratch[0..<n])
                drainFrames()
            } else if n == 0 {
                close(reason: "DNS TCP upstream EOF")
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                close(reason: "DNS TCP recv error")
                return
            }
        }
    }

    private func drainFrames() {
        while rxBuffer.count - rxOffset >= 2 {
            let b0 = rxBuffer[rxOffset]
            let b1 = rxBuffer[rxOffset + 1]
            let frameLen = (Int(b0) << 8) | Int(b1)
            guard frameLen > 0 else {
                close(reason: "Invalid DNS TCP frame length 0")
                return
            }
            guard rxBuffer.count - rxOffset >= 2 + frameLen else {
                break
            }
            var response = Data(rxBuffer[(rxOffset + 2)..<(rxOffset + 2 + frameLen)])
            rxOffset += 2 + frameLen

            if response.count >= 2 {
                let wireId = (UInt16(response[0]) << 8) | UInt16(response[1])
                if let item = inFlight.removeValue(forKey: wireId) {
                    item.timeoutTimer.cancel()
                    response[0] = item.origTx0
                    response[1] = item.origTx1
                    item.completion(.success(response))
                }
            }
        }

        if rxOffset == rxBuffer.count {
            rxBuffer.removeAll(keepingCapacity: rxBuffer.capacity <= 32768)
            rxOffset = 0
        } else if rxOffset >= 16384 && rxOffset * 2 >= rxBuffer.count {
            rxBuffer.removeFirst(rxOffset)
            rxOffset = 0
        }
    }

    func close(reason: String, cause: DnsFailureCause = .upstreamFailed) {
        guard !isClosed else { return }
        isClosed = true
        ready = false
        flowLease?.end()
        flowLease = nil
        dialStream?.close()
        dialStream = nil
        stream?.close()
        stream = nil

        let queued = pendingBeforeReady
        pendingBeforeReady.removeAll()
        for item in queued {
            item.completion(.failure(cause))
        }

        let active = inFlight
        inFlight.removeAll()
        for (_, item) in active {
            item.timeoutTimer.cancel()
            item.completion(.failure(cause))
        }
        onDead(self)
    }
}

// MARK: - DNS Cache & Coalescing

/// Caches upstream answers for the UDP DNS forwarder.
///
/// How long an answer is kept follows the answer itself (RFC 1035, RFC 2308):
/// - a positive answer for its smallest record TTL, up to `maxPositiveTtl`; TTL 0 is not cached
/// - a negative answer (NXDOMAIN, or NOERROR with no records) for the SOA's negative TTL, up to
///   `maxNegativeTtl`, or `negativeTtlWithoutSoa` when it carries no SOA
/// - nothing else (SERVFAIL, REFUSED, truncated replies)
///
/// Entries are keyed by `cacheKey(from:)`: the question plus the query flags and EDNS options
/// that change the answer, so a DNSSEC (DO) query never gets a reply meant for a plain one.
final class DnsResponseCache: @unchecked Sendable {
    private struct Entry {
        let response: Data
        let storedAt: Date
        let expiresAt: Date
        var lastAccess: Date
    }

    static let maxPositiveTtl: TimeInterval = 3600
    static let maxNegativeTtl: TimeInterval = 300
    static let negativeTtlWithoutSoa: TimeInterval = 5
    /// The UDP reply limit for a client that does not use EDNS (RFC 1035 4.2.1).
    static let classicUdpPayloadLimit = 512

    private let maxEntries = 2048
    private let lock = NSLock()
    private var entries: [Data: Entry] = [:]

    init() {}

    var count: Int { lock.withLock { entries.count } }

    func lookup(query: Data, now: Date = Date()) -> Data? {
        guard let key = DnsResponseCache.cacheKey(from: query), query.count >= 2 else { return nil }
        let hit = lock.withLock { () -> (Data, Date)? in
            guard var entry = entries[key] else { return nil }
            if entry.expiresAt <= now {
                entries.removeValue(forKey: key)
                return nil
            }
            entry.lastAccess = now
            entries[key] = entry
            return (entry.response, entry.storedAt)
        }
        guard let (cached, storedAt) = hit, cached.count >= 2 else { return nil }
        let elapsed = UInt32(max(0, Int(now.timeIntervalSince(storedAt))))
        var reply = DnsResponseCache.withDecrementedTTLs(in: cached, subtractSeconds: elapsed)
        reply[0] = query[0]
        reply[1] = query[1]
        return reply
    }

    func store(query: Data, response: Data, now: Date = Date()) {
        guard let key = DnsResponseCache.cacheKey(from: query),
              let ttl = DnsResponseCache.cacheLifetime(for: response),
              ttl > 0 else { return }

        lock.withLock {
            if entries.count >= maxEntries {
                // First prune expired entries, then evict oldest-accessed quarter if still full.
                for (k, v) in entries where v.expiresAt <= now {
                    entries.removeValue(forKey: k)
                }
                if entries.count >= maxEntries {
                    let dropCount = max(1, entries.count / 4)
                    let oldest = entries.sorted { $0.value.lastAccess < $1.value.lastAccess }.prefix(dropCount)
                    for (k, _) in oldest {
                        entries.removeValue(forKey: k)
                    }
                }
            }
            entries[key] = Entry(response: response, storedAt: now, expiresAt: now.addingTimeInterval(ttl), lastAccess: now)
        }
    }

    static func withDecrementedTTLs(in response: Data, subtractSeconds age: UInt32) -> Data {
        guard age > 0, response.count >= 12 else { return response }
        var out = response
        let qdCount = Int(out[4]) << 8 | Int(out[5])
        let anCount = Int(out[6]) << 8 | Int(out[7])
        let nsCount = Int(out[8]) << 8 | Int(out[9])
        let arCount = Int(out[10]) << 8 | Int(out[11])
        let totalRRs = anCount + nsCount + arCount
        guard totalRRs > 0 else { return out }

        var offset = 12
        for _ in 0..<qdCount {
            guard let next = skipDnsName(in: out, startingAt: offset), next + 4 <= out.count else {
                return out
            }
            offset = next + 4
        }

        for _ in 0..<min(totalRRs, 64) {
            guard let nameEnd = skipDnsName(in: out, startingAt: offset), nameEnd + 10 <= out.count else {
                break
            }
            let rrType = (UInt16(out[nameEnd]) << 8) | UInt16(out[nameEnd + 1])
            let rdLength = Int(out[nameEnd + 8]) << 8 | Int(out[nameEnd + 9])
            let nextRR = nameEnd + 10 + rdLength
            guard nextRR <= out.count else { break }

            // EDNS0 OPT (type 41) packs flags/extended-RCODE into the 32-bit TTL field.
            if rrType != 41 {
                let orig = (UInt32(out[nameEnd + 4]) << 24)
                    | (UInt32(out[nameEnd + 5]) << 16)
                    | (UInt32(out[nameEnd + 6]) << 8)
                    | UInt32(out[nameEnd + 7])
                let updated: UInt32 = orig > age ? max(1, orig - age) : 1
                out[nameEnd + 4] = UInt8((updated >> 24) & 0xff)
                out[nameEnd + 5] = UInt8((updated >> 16) & 0xff)
                out[nameEnd + 6] = UInt8((updated >> 8) & 0xff)
                out[nameEnd + 7] = UInt8(updated & 0xff)
            }
            offset = nextRR
        }
        return out
    }

    /// How long `response` may be cached, or nil when it must not be.
    static func cacheLifetime(for response: Data) -> TimeInterval? {
        guard response.count >= 12 else { return nil }
        // TC: the upstream reply is incomplete.
        if response[2] & 0x02 != 0 { return nil }
        let rcode = response[3] & 0x0f
        let anCount = Int(response[6]) << 8 | Int(response[7])
        switch rcode {
        case 0 where anCount > 0:
            guard let ttl = minimumAnswerTTL(from: response) else { return nil }
            return min(maxPositiveTtl, TimeInterval(ttl))
        case 0, 3:
            guard let ttl = negativeTTL(from: response) else { return negativeTtlWithoutSoa }
            return min(maxNegativeTtl, TimeInterval(ttl))
        default:
            return nil
        }
    }

    /// RFC 2181 8: a TTL with the top bit set is treated as zero.
    private static func sanitizedTTL(_ ttl: UInt32) -> UInt32 {
        ttl & 0x8000_0000 != 0 ? 0 : ttl
    }

    /// The negative-caching TTL of a negative answer (RFC 2308 5): the smaller of the SOA
    /// record's TTL and its MINIMUM field. Nil when the authority section has no readable SOA.
    static func negativeTTL(from response: Data) -> UInt32? {
        guard response.count >= 12 else { return nil }
        let qdCount = Int(response[4]) << 8 | Int(response[5])
        let anCount = Int(response[6]) << 8 | Int(response[7])
        let nsCount = Int(response[8]) << 8 | Int(response[9])
        guard nsCount > 0 else { return nil }
        var offset = 12
        for _ in 0..<qdCount {
            guard let next = skipDnsName(in: response, startingAt: offset), next + 4 <= response.count else {
                return nil
            }
            offset = next + 4
        }
        for index in 0..<min(anCount + nsCount, 64) {
            guard let nameEnd = skipDnsName(in: response, startingAt: offset), nameEnd + 10 <= response.count else {
                return nil
            }
            let rrType = UInt16(response[nameEnd]) << 8 | UInt16(response[nameEnd + 1])
            let rdLength = Int(response[nameEnd + 8]) << 8 | Int(response[nameEnd + 9])
            let rdStart = nameEnd + 10
            let nextRR = rdStart + rdLength
            guard nextRR <= response.count else { return nil }
            if index >= anCount, rrType == 6 {
                let rrTtl = readUInt32(response, at: nameEnd + 4)
                guard let mnameEnd = skipDnsName(in: response, startingAt: rdStart),
                      let rnameEnd = skipDnsName(in: response, startingAt: mnameEnd),
                      rnameEnd + 20 <= nextRR else { return nil }
                let minimum = readUInt32(response, at: rnameEnd + 16)
                return sanitizedTTL(min(rrTtl, minimum))
            }
            offset = nextRR
        }
        return nil
    }

    private static func readUInt32(_ data: Data, at index: Int) -> UInt32 {
        UInt32(data[index]) << 24 | UInt32(data[index + 1]) << 16 | UInt32(data[index + 2]) << 8 | UInt32(data[index + 3])
    }

    /// A query's EDNS(0) OPT record (RFC 6891).
    struct Edns: Equatable {
        /// The largest UDP reply the client accepts.
        let udpPayloadSize: Int
        /// The DNSSEC OK bit: the client wants signatures in the reply.
        let dnssecOK: Bool
        /// The record's options (client subnet, cookie, padding, ...), as sent.
        let options: Data
        /// The whole OPT record, as sent.
        let record: Data
    }

    /// The OPT record in the additional section of `packet`, or nil when it has none.
    static func edns(from packet: Data) -> Edns? {
        guard packet.count >= 12 else { return nil }
        let qdCount = Int(packet[4]) << 8 | Int(packet[5])
        let anCount = Int(packet[6]) << 8 | Int(packet[7])
        let nsCount = Int(packet[8]) << 8 | Int(packet[9])
        let arCount = Int(packet[10]) << 8 | Int(packet[11])
        guard arCount > 0 else { return nil }
        var offset = 12
        for _ in 0..<qdCount {
            guard let next = skipDnsName(in: packet, startingAt: offset), next + 4 <= packet.count else {
                return nil
            }
            offset = next + 4
        }
        let total = anCount + nsCount + arCount
        guard total <= 256 else { return nil }
        for index in 0..<total {
            guard let nameEnd = skipDnsName(in: packet, startingAt: offset), nameEnd + 10 <= packet.count else {
                return nil
            }
            let rrType = UInt16(packet[nameEnd]) << 8 | UInt16(packet[nameEnd + 1])
            let rdLength = Int(packet[nameEnd + 8]) << 8 | Int(packet[nameEnd + 9])
            let nextRR = nameEnd + 10 + rdLength
            guard nextRR <= packet.count else { return nil }
            if index >= anCount + nsCount, rrType == 41 {
                return Edns(
                    // CLASS carries the UDP payload size.
                    udpPayloadSize: Int(packet[nameEnd + 2]) << 8 | Int(packet[nameEnd + 3]),
                    // TTL carries extended RCODE, version, then flags; DO is the top flag bit.
                    dnssecOK: packet[nameEnd + 6] & 0x80 != 0,
                    options: Data(packet[(nameEnd + 10)..<nextRR]),
                    record: Data(packet[offset..<nextRR])
                )
            }
            offset = nextRR
        }
        return nil
    }

    /// The key for caching and coalescing: the question (`questionKey`) plus everything in the
    /// query that changes the answer. That is the RD, AD and CD flags, whether EDNS is used, the
    /// DO bit and the EDNS options (a client subnet or cookie makes a reply specific to the
    /// asker). The transaction ID and the UDP size are left out: the size only decides
    /// truncation, which `fittedForUdp` applies per client.
    static func cacheKey(from query: Data) -> Data? {
        guard var key = questionKey(from: query) else { return nil }
        key.append(query[2] & 0x01)          // RD
        key.append(query[3] & 0x30)          // AD, CD
        if let edns = edns(from: query) {
            key.append(edns.dnssecOK ? 0x03 : 0x01)
            key.append(edns.options)
        } else {
            key.append(0x00)
        }
        return key
    }

    /// The largest UDP reply `query`'s sender accepts: its EDNS size, never below 512, or 512
    /// without EDNS.
    static func udpPayloadLimit(forQuery query: Data) -> Int {
        guard let edns = edns(from: query) else { return classicUdpPayloadLimit }
        return max(classicUdpPayloadLimit, edns.udpPayloadSize)
    }

    /// `reply` as it may be sent over UDP to the sender of `query`. A reply over the sender's
    /// limit becomes its header and question with TC set (plus the reply's OPT record when that
    /// still fits), which tells the client to ask again over TCP (RFC 1035 4.2.1, RFC 6891 7).
    static func fittedForUdp(_ reply: Data, query: Data) -> (reply: Data, truncated: Bool) {
        let limit = udpPayloadLimit(forQuery: query)
        guard reply.count > limit else { return (reply, false) }

        if reply.count >= 12,
           Int(reply[4]) << 8 | Int(reply[5]) == 1,
           let qnameEnd = skipDnsName(in: reply, startingAt: 12),
           qnameEnd + 4 <= reply.count {
            var out = Data(reply[0..<12])
            out[2] |= 0x02                      // TC
            out[6] = 0; out[7] = 0               // ANCOUNT
            out[8] = 0; out[9] = 0               // NSCOUNT
            out[10] = 0; out[11] = 0             // ARCOUNT
            out.append(reply[12..<(qnameEnd + 4)])
            if let opt = edns(from: reply)?.record, out.count + opt.count <= limit {
                out.append(opt)
                out[11] = 1
            }
            return (out, true)
        }
        // An oversized reply we cannot read: an empty truncated answer to the query.
        guard var out = buildErrorResponse(from: query, rcode: 0) else { return (Data(), true) }
        out[2] |= 0x02
        return (out, true)
    }

    /// Extracts an ASCII-lowercased DNS question key (QNAME + QTYPE + QCLASS).
    static func questionKey(from packet: Data) -> Data? {
        guard packet.count > 16, packet[4] == 0, packet[5] == 1 else { return nil }
        var index = 12
        var key = Data(capacity: 64)
        while index < packet.count {
            let length = Int(packet[index])
            key.append(packet[index])
            index += 1
            if length == 0 { break }
            if (length & 0xc0) != 0 { return nil }
            guard index + length <= packet.count else { return nil }
            for i in index..<(index + length) {
                let c = packet[i]
                key.append((c >= 65 && c <= 90) ? (c + 32) : c)
            }
            index += length
        }
        guard index + 4 <= packet.count else { return nil }
        key.append(packet[index..<(index + 4)])
        return key
    }

    /// Returns the DNS QTYPE (`1` = A, `28` = AAAA, etc.) for the first question in `packet`.
    static func questionType(from packet: Data) -> UInt16? {
        guard packet.count > 16, packet[4] == 0, packet[5] == 1 else { return nil }
        guard let qnameEnd = skipDnsName(in: packet, startingAt: 12), qnameEnd + 4 <= packet.count else {
            return nil
        }
        return (UInt16(packet[qnameEnd]) << 8) | UInt16(packet[qnameEnd + 1])
    }

    /// Builds a minimal RFC 1035 DNS reply echoing the single question with the requested `rcode`
    /// (`0` = NOERROR with 0 answers, `2` = SERVFAIL), preserving the client's transaction ID and RD flag.
    static func buildErrorResponse(from query: Data, rcode: UInt8) -> Data? {
        guard query.count >= 12,
              let qnameEnd = skipDnsName(in: query, startingAt: 12),
              qnameEnd + 4 <= query.count else {
            return nil
        }
        let questionEnd = qnameEnd + 4
        var out = Data(capacity: questionEnd)
        out.append(query[0])
        out.append(query[1])
        let rd = query[2] & 0x01
        out.append(0x80 | rd)               // QR=1, Opcode=0, RD preserved
        out.append(0x80 | (rcode & 0x0f))   // RA=1, Z=0, RCODE
        out.append(contentsOf: [0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]) // QDCOUNT=1, AN/NS/AR=0
        out.append(query[12..<questionEnd])
        return out
    }

    private static func skipDnsName(in packet: Data, startingAt start: Int) -> Int? {
        var idx = start
        var steps = 0
        while idx < packet.count && steps < 128 {
            steps += 1
            let len = Int(packet[idx])
            if len == 0 {
                return idx + 1
            }
            if (len & 0xc0) == 0xc0 {
                guard idx + 2 <= packet.count else { return nil }
                return idx + 2
            }
            if (len & 0xc0) != 0 {
                return nil
            }
            idx += 1 + len
        }
        return nil
    }

    static func minimumAnswerTTL(from response: Data) -> UInt32? {
        guard response.count >= 12 else { return nil }
        let qdCount = Int(response[4]) << 8 | Int(response[5])
        let anCount = Int(response[6]) << 8 | Int(response[7])
        guard anCount > 0 else { return nil }

        var offset = 12
        for _ in 0..<qdCount {
            guard let next = skipDnsName(in: response, startingAt: offset), next + 4 <= response.count else {
                return nil
            }
            offset = next + 4
        }

        var minTtl: UInt32?
        for _ in 0..<min(anCount, 16) {
            guard let nameEnd = skipDnsName(in: response, startingAt: offset), nameEnd + 10 <= response.count else {
                break
            }
            let ttl = (UInt32(response[nameEnd + 4]) << 24)
                | (UInt32(response[nameEnd + 5]) << 16)
                | (UInt32(response[nameEnd + 6]) << 8)
                | UInt32(response[nameEnd + 7])
            let rdLength = Int(response[nameEnd + 8]) << 8 | Int(response[nameEnd + 9])
            let nextRR = nameEnd + 10 + rdLength
            guard nextRR <= response.count else { break }
            let usable = sanitizedTTL(ttl)
            minTtl = minTtl.map { min($0, usable) } ?? usable
            offset = nextRR
        }
        return minTtl
    }
}

/// Coalesces identical questions while one forward is outstanding, and bounds the work: how
/// many distinct questions can be outstanding, and how many clients can wait on one.
final class DnsPendingQueries: @unchecked Sendable {
    enum JoinResult: Equatable {
        /// The first asker: forward the query. `token` names this forward, so a late failure
        /// from it cannot end a newer forward of the same question.
        case forward(token: UInt64)
        /// Waiting on a forward that is already out.
        case joined
        /// Too many questions outstanding, or too many waiters on this one: answer SERVFAIL.
        case overloaded
        /// The packet has no readable question.
        case invalid
    }

    static let defaultMaxQuestions = 256
    static let defaultMaxWaitersPerQuestion = 32

    private struct Entry {
        let token: UInt64
        let startedAt: UInt64
        var waiters: [(Data?) -> Void]
    }

    private let lock = NSLock()
    private let maxQuestions: Int
    private let maxWaitersPerQuestion: Int
    private var pending: [Data: Entry] = [:]
    private var nextToken: UInt64 = 1

    init(maxQuestions: Int = defaultMaxQuestions, maxWaitersPerQuestion: Int = defaultMaxWaitersPerQuestion) {
        self.maxQuestions = max(1, maxQuestions)
        self.maxWaitersPerQuestion = max(1, maxWaitersPerQuestion)
    }

    /// Distinct questions waiting for an answer, and how long the oldest has waited.
    func snapshot(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> (questions: Int, oldestWaitMs: UInt64) {
        lock.withLock {
            let oldest = pending.values.map(\.startedAt).min()
            return (pending.count, oldest.map { (nowNs &- $0) / 1_000_000 } ?? 0)
        }
    }

    func join(query: Data, onResolved: @escaping (Data?) -> Void) -> JoinResult {
        guard let key = DnsResponseCache.cacheKey(from: query) else { return .invalid }
        return lock.withLock {
            if var entry = pending[key] {
                guard entry.waiters.count < maxWaitersPerQuestion else { return .overloaded }
                entry.waiters.append(onResolved)
                pending[key] = entry
                return .joined
            }
            guard pending.count < maxQuestions else { return .overloaded }
            let token = nextToken
            nextToken &+= 1
            pending[key] = Entry(token: token, startedAt: DispatchTime.now().uptimeNanoseconds, waiters: [onResolved])
            return .forward(token: token)
        }
    }

    /// Hands an answer to everyone waiting on its question, whichever forward produced it.
    func resolve(query: Data, response: Data) {
        guard let key = DnsResponseCache.cacheKey(from: query) else { return }
        let callbacks = lock.withLock { pending.removeValue(forKey: key)?.waiters ?? [] }
        for cb in callbacks {
            cb(response)
        }
    }

    /// Ends the forward named `token` without an answer. Returns how many waiters it failed;
    /// zero when the question was already answered or belongs to a newer forward.
    @discardableResult
    func fail(query: Data, token: UInt64) -> Int {
        guard let key = DnsResponseCache.cacheKey(from: query) else { return 0 }
        let callbacks: [(Data?) -> Void] = lock.withLock {
            guard let entry = pending[key], entry.token == token else { return [] }
            pending.removeValue(forKey: key)
            return entry.waiters
        }
        for cb in callbacks {
            cb(nil)
        }
        return callbacks.count
    }

    /// Fails every outstanding question (the server is stopping or blocking traffic).
    func failAll() {
        let all = lock.withLock { () -> [(Data?) -> Void] in
            let waiters = pending.values.flatMap(\.waiters)
            pending.removeAll()
            return waiters
        }
        for cb in all {
            cb(nil)
        }
    }
}

final class DnsRelayState: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var completed = false

    func appendAndExtract(_ chunk: Data) -> Data? {
        lock.withLock {
            if completed { return nil }
            buffer.append(chunk)
            guard buffer.count >= 2 else { return nil }
            let length = Int(buffer[0]) << 8 | Int(buffer[1])
            guard length > 0, buffer.count >= length + 2 else { return nil }
            completed = true
            return Data(buffer[2..<(length + 2)])
        }
    }

    func markFailedIfIncomplete() -> Bool {
        lock.withLock {
            if completed { return false }
            completed = true
            return true
        }
    }
}

// MARK: - Per-Connection SOCKS5 State Machine

private final class Socks5TcpConnection: @unchecked Sendable {
    private enum Phase {
        case greeting
        case request
        case udpControl
        case dialing
        case relaying
        case closed
    }

    private let clientStream: PosixStream
    private let transport: TunnelTransport
    private let localPort: UInt16
    private let udpRelayPort: UInt16
    private let udpAssociationLifetime: TimeInterval
    private let queue: DispatchQueue
    private let ipv6Capability: IPv6CapabilityTracker
    private let isKillSwitchBlocking: () -> Bool
    private let openUdpRelay: (@escaping () -> Void) -> UdpAssociationRelay?
    private let closeUdpRelay: (UdpAssociationRelay) -> Void
    private let onTrace: (String) -> Void
    private let onErrorLog: (String) -> Void
    private let metricsCollector: RuntimeMetricsCollector?
    private let onTcpConnectStart: () -> Void
    private let onTraffic: (UInt64, UInt64) -> Void
    private let onClose: (Socks5TcpConnection, Bool) -> Void

    private var phase: Phase = .greeting
    /// This connection is a UDP association counted in the metrics; uncounted when it closes.
    private var countsAsUdpAssociation = false
    /// This association's own relay socket, if it has one.
    private var udpRelay: UdpAssociationRelay?
    private var rxBuffer: [UInt8] = []
    private var countedAsActiveTcp = false
    private var clientReadEOF = false
    private var holdsIPv6Probe = false
    private var flowLease: PoolFlowLease?
    private weak var openSshPool: OpenSshPortPool?
    private var openSshWorker: PoolWorker?
    private var relayStartedNs: UInt64 = 0
    private var relaySentAnyByte = false
    private var relayReceivedAnyByte = false

    private var dialStream: PosixStream?
    private var relay: PosixRelay?
    private var channel: Channel?
    private var channelSession: SocketSession?
    private let scratch: UnsafeMutablePointer<UInt8>
    private let ownsScratch: Bool

    init(
        clientFd: Int32,
        transport: TunnelTransport,
        localPort: UInt16,
        udpRelayPort: UInt16,
        udpAssociationLifetime: TimeInterval,
        queue: DispatchQueue,
        ipv6Capability: IPv6CapabilityTracker,
        isKillSwitchBlocking: @escaping () -> Bool,
        openUdpRelay: @escaping (@escaping () -> Void) -> UdpAssociationRelay? = { _ in nil },
        closeUdpRelay: @escaping (UdpAssociationRelay) -> Void = { _ in },
        onTrace: @escaping (String) -> Void,
        onErrorLog: @escaping (String) -> Void,
        metricsCollector: RuntimeMetricsCollector?,
        onTcpConnectStart: @escaping () -> Void,
        onTraffic: @escaping (UInt64, UInt64) -> Void,
        onClose: @escaping (Socks5TcpConnection, Bool) -> Void
    ) {
        self.clientStream = PosixStream(fd: clientFd, queue: queue)
        self.transport = transport
        self.localPort = localPort
        self.udpRelayPort = udpRelayPort
        self.udpAssociationLifetime = udpAssociationLifetime
        self.queue = queue
        self.ipv6Capability = ipv6Capability
        self.isKillSwitchBlocking = isKillSwitchBlocking
        self.openUdpRelay = openUdpRelay
        self.closeUdpRelay = closeUdpRelay
        self.onTrace = onTrace
        self.onErrorLog = onErrorLog
        self.metricsCollector = metricsCollector
        self.onTcpConnectStart = onTcpConnectStart
        self.onTraffic = onTraffic
        self.onClose = onClose
        if let pooled = ProxyWorkerPool.sharedScratch(for: queue) {
            self.scratch = pooled
            self.ownsScratch = false
        } else {
            self.scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 262_144)
            self.ownsScratch = true
        }
    }

    deinit {
        if ownsScratch {
            scratch.deallocate()
        }
    }

    func start() {
        guard phase != .closed else { return }
        clientStream.startSources(enableRead: true, enableWrite: false)
        clientStream.onError = { [weak self] _, _ in
            self?.closeOnQueue()
        }
        clientStream.onReadable = { [weak self] stream in
            self?.handleHandshakeReadable(stream)
        }
    }

    private func handleHandshakeReadable(_ stream: PosixStream) {
        while phase == .greeting || phase == .request || phase == .udpControl {
            let n = Darwin.recv(stream.fd, scratch, 4096, 0)
            if n > 0 {
                if phase == .udpControl {
                    continue
                }
                rxBuffer.append(contentsOf: UnsafeBufferPointer(start: scratch, count: n))
                if phase == .greeting {
                    parseGreeting()
                }
                if phase == .request {
                    parseRequest()
                }
            } else if n == 0 {
                closeOnQueue()
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                closeOnQueue()
                return
            }
        }
    }

    private func parseGreeting() {
        guard rxBuffer.count >= 2 else { return }
        guard rxBuffer[0] == 5 else {
            closeOnQueue()
            return
        }
        let methodCount = Int(rxBuffer[1])
        guard rxBuffer.count >= 2 + methodCount else { return }
        rxBuffer.removeFirst(2 + methodCount)

        phase = .request
        // Write method selection reply immediately without blocking pipelined CONNECT parsing.
        if !clientStream.writeBytes([5, 0]) {
            closeOnQueue()
        }
    }

    private func parseRequest() {
        guard rxBuffer.count >= 4 else { return }
        guard rxBuffer[0] == 5 else {
            closeOnQueue()
            return
        }
        let command = rxBuffer[1]
        let atyp = rxBuffer[3]
        let host: String
        let offset: Int
        switch atyp {
        case 1:
            guard rxBuffer.count >= 10 else { return }
            host = "\(rxBuffer[4]).\(rxBuffer[5]).\(rxBuffer[6]).\(rxBuffer[7])"
            offset = 8
        case 3:
            guard rxBuffer.count >= 5 else { return }
            let length = Int(rxBuffer[4])
            guard rxBuffer.count >= 5 + length + 2 else { return }
            host = String(bytes: rxBuffer[5..<(5 + length)], encoding: .utf8) ?? ""
            offset = 5 + length
        case 4:
            guard rxBuffer.count >= 22 else { return }
            host = (0..<8).map { i in String(format: "%02x%02x", rxBuffer[4 + i * 2], rxBuffer[5 + i * 2]) }.joined(separator: ":")
            offset = 20
        default:
            replyAndClose(code: 8)
            return
        }

        let targetPort = (Int(rxBuffer[offset]) << 8) | Int(rxBuffer[offset + 1])
        rxBuffer.removeFirst(offset + 2)

        guard command == 1 else {
            if command == 3 {
                phase = .udpControl
                let blocked = isKillSwitchBlocking()
                if let peak = metricsCollector?.recordUdpAssociationOpened(whileBlocked: blocked) {
                    transport.log("[UDP] \(peak) associations open at once, a new peak (kill switch \(blocked ? "blocking" : "off"))")
                }
                countsAsUdpAssociation = true
                // Its own socket, so the server knows which datagrams are this association's
                // and can end it once its DNS answers are out.
                let relay = openUdpRelay { [weak self] in self?.close() }
                udpRelay = relay
                let relayPort = relay?.port ?? udpRelayPort
                let reply: [UInt8] = [5, 0, 0, 1, 127, 0, 0, 1, UInt8(relayPort >> 8), UInt8(relayPort & 255)]
                if !clientStream.writeBytes(reply) {
                    closeOnQueue()
                    return
                }
                // Closing the control connection ends the client's association; see
                // `Socks5Server.defaultUdpAssociationLifetime(relaysNonDnsUdp:)`.
                let lifetime = Socks5Server.udpAssociationLifetime(
                    base: udpAssociationLifetime,
                    killSwitchBlocking: blocked
                )
                queue.asyncAfter(deadline: .now() + lifetime) { [weak self] in
                    guard let self, self.phase == .udpControl else { return }
                    self.closeOnQueue()
                }
            } else {
                replyAndClose(code: 7)
            }
            return
        }

        guard !host.isEmpty, targetPort > 0 else {
            replyAndClose(code: 4)
            return
        }

        let isIPv6Target = (atyp == 4)
        if isIPv6Target {
            let decision = ipv6Capability.beginAttempt()
            if !decision.allowed {
                replyAndClose(code: 4)
                return
            }
            holdsIPv6Probe = decision.isProbe
        }

        phase = .dialing
        clientStream.setReadingEnabled(false)
        countedAsActiveTcp = true
        onTcpConnectStart()
        openTunnel(host: host, port: targetPort, isIPv6: isIPv6Target)
    }

    private func openTunnel(host: String, port: Int, isIPv6: Bool) {
        if isKillSwitchBlocking() {
            onTrace("[SOCKS5] Kill switch active; blocking \(host):\(port)")
            replyAndClose(code: 5)
            return
        }
        onTrace("[SOCKS5] CONNECT \(host):\(port)")
        switch transport {
        case .openSsh(let pool, _):
            dialOpenSshPool(host: host, port: port, isIPv6: isIPv6, pool: pool, attempt: 0)

        case .libssh2(let box):
            let session = box.current
            Task { [weak self] in
                await self?.openLibsshTunnel(session: session, host: host, port: port, isIPv6: isIPv6)
            }
        }
    }

    private func dialOpenSshPool(
        host: String,
        port: Int,
        isIPv6: Bool,
        pool: OpenSshPortPool,
        attempt: Int,
        excluding: UInt16? = nil
    ) {
        guard phase == .dialing, !isKillSwitchBlocking(), let worker = pool.nextWorker(excluding: excluding) else {
            replyAndClose(code: 5)
            return
        }
        let upPort = worker.port
        // The lease counts the dial in progress as load on this worker.
        flowLease?.end()
        flowLease = pool.beginFlow(on: worker)

        let dialTimeout: TimeInterval = (attempt == 0 && pool.count > 1) ? 3.0 : 7.0
        dialStream = Socks5Dialer.dialPosix(
            to: host,
            port: port,
            viaSocksPort: upPort,
            queue: queue,
            timeoutSeconds: dialTimeout
        ) { [weak self] result in
            guard let self else { return }
            self.dialStream = nil
            guard self.phase == .dialing else {
                if case .success(let (up, _)) = result { up.close() }
                return
            }

            switch result {
            case .success(let (upstream, leftover)):
                if isIPv6 {
                    self.holdsIPv6Probe = false
                    self.ipv6Capability.recordSuccess()
                }
                self.phase = .relaying
                pool.recordDialSuccess(on: upPort, generation: worker.generation)
                self.openSshPool = pool
                self.openSshWorker = worker
                self.relayStartedNs = DispatchTime.now().uptimeNanoseconds
                self.relaySentAnyByte = !self.rxBuffer.isEmpty
                self.relayReceivedAnyByte = !leftover.isEmpty
                if !leftover.isEmpty {
                    pool.recordUpstreamProgress(on: upPort, generation: worker.generation)
                    self.flowLease?.noteUpstreamBytes()
                }
                var clientHead: [UInt8] = [5, 0, 0, 1, 0, 0, 0, 0, 0, 0]
                if !leftover.isEmpty {
                    self.onTraffic(0, UInt64(leftover.count))
                    clientHead.append(contentsOf: leftover)
                }
                guard self.clientStream.writeBytes(clientHead) else {
                    upstream.close()
                    self.closeOnQueue()
                    return
                }

                if !self.rxBuffer.isEmpty {
                    let initial = self.rxBuffer
                    self.rxBuffer.removeAll(keepingCapacity: false)
                    self.onTraffic(UInt64(initial.count), 0)
                    guard upstream.writeBytes(initial) else {
                        upstream.close()
                        self.closeOnQueue()
                        return
                    }
                }

                let posixRelay = PosixRelay(
                    client: self.clientStream,
                    upstream: upstream,
                    onBytes: { [weak self] sent, received in
                        guard let self else { return }
                        if sent > 0 {
                            self.relaySentAnyByte = true
                        }
                        if received > 0 {
                            if !self.relayReceivedAnyByte {
                                self.relayReceivedAnyByte = true
                                pool.recordUpstreamProgress(on: upPort, generation: worker.generation)
                            }
                            self.flowLease?.noteUpstreamBytes()
                        }
                        self.onTraffic(UInt64(sent), UInt64(received))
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
                let wasQuarantined = pool.isQuarantined(upPort)
                let failureKind = pool.recordDialFailure(on: upPort, error: err, generation: worker.generation)
                if !wasQuarantined && pool.isQuarantined(upPort) {
                    self.metricsCollector?.incrementWorkerQuarantines()
                }
                // Retry once on another OpenSSH tunnel worker only when the failure points to the
                // worker/path rather than a definitive remote destination refusal.
                if attempt == 0 && pool.count > 1 && failureKind.shouldRetryAlternateWorker {
                    self.metricsCollector?.incrementCrossWorkerRetries()
                    self.dialOpenSshPool(
                        host: host,
                        port: port,
                        isIPv6: isIPv6,
                        pool: pool,
                        attempt: 1,
                        excluding: upPort
                    )
                    return
                }
                if isIPv6 {
                    let nsErr = err as NSError
                    let wasProbe = self.holdsIPv6Probe
                    self.holdsIPv6Probe = false
                    if wasProbe || (1...8).contains(nsErr.code) {
                        self.ipv6Capability.recordFailure {
                            self.onErrorLog("[SOCKS5] IPv6 unavailable on VPS (code \(nsErr.code)); fast-failing IPv6 -> IPv4 for 300s")
                        }
                    } else {
                        self.onErrorLog("[SOCKS5] CONNECT failed \(host):\(port): \(err.localizedDescription)")
                    }
                } else {
                    self.onErrorLog("[SOCKS5] CONNECT failed \(host):\(port): \(err.localizedDescription)")
                }
                self.replyAndClose(code: isIPv6 ? 4 : 5)
            }
        }
    }

    private func openLibsshTunnel(session: SocketSession, host: String, port: Int, isIPv6: Bool) async {
        let channel = await session.tunnelTcp(
            host: host,
            port: Int32(port),
            originatingHost: "127.0.0.1",
            originatingPort: Int32(localPort)
        ) { [weak self] _, out, _, eof in
            guard let self else { return }
            self.queue.async {
                guard self.phase == .relaying else { return }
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

        guard let channel else {
            queue.async { [weak self] in
                guard let self else { return }
                if isIPv6 {
                    self.holdsIPv6Probe = false
                    self.ipv6Capability.recordFailure {
                        self.onErrorLog("[SOCKS5] IPv6 unavailable on VPS; fast-failing IPv6 -> IPv4 for 300s")
                    }
                } else {
                    self.onErrorLog("[SOCKS5] CONNECT failed \(host):\(port) via libssh2")
                }
                self.replyAndClose(code: isIPv6 ? 4 : 5)
            }
            return
        }

        queue.async { [weak self] in
            guard let self else { return }
            guard self.phase == .dialing else {
                if self.holdsIPv6Probe {
                    self.holdsIPv6Probe = false
                    self.ipv6Capability.releaseProbeIfCancelled()
                }
                Task {
                    await channel.close()
                    session.unregister(channel: channel)
                }
                return
            }
            if isIPv6 {
                self.holdsIPv6Probe = false
                self.ipv6Capability.recordSuccess()
            }
            self.channel = channel
            self.channelSession = session
            self.phase = .relaying
            session.activate(channel: channel)

            guard self.clientStream.writeBytes([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]) else {
                self.closeOnQueue()
                return
            }

            if !self.rxBuffer.isEmpty {
                let initial = Data(self.rxBuffer)
                self.rxBuffer.removeAll(keepingCapacity: false)
                self.onTraffic(UInt64(initial.count), 0)
                Task { [weak self] in
                    await channel.send(initial) { sent in
                        self?.queue.async {
                            guard let self, self.phase == .relaying else { return }
                            if sent != initial.count {
                                self.closeOnQueue()
                            } else {
                                self.startLibsshReadPump(channel: channel)
                            }
                        }
                    }
                }
            } else {
                self.startLibsshReadPump(channel: channel)
            }
        }
    }

    private func startLibsshReadPump(channel: Channel) {
        clientStream.onReadable = { [weak self] stream in
            guard let self, self.phase == .relaying else { return }
            let n = Darwin.read(stream.fd, self.scratch, 262_144)
            if n > 0 {
                stream.setReadingEnabled(false)
                let payload = Data(bytes: self.scratch, count: n)
                self.onTraffic(UInt64(n), 0)
                Task { [weak self] in
                    await channel.send(payload) { sent in
                        self?.queue.async {
                            guard let self, self.phase == .relaying else { return }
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

    private func replyAndClose(code: UInt8) {
        if phase != .closed {
            _ = clientStream.writeBytes([5, code, 0, 1, 0, 0, 0, 0, 0, 0])
        }
        closeOnQueue()
    }

    func close() {
        queue.async {
            self.closeOnQueue()
        }
    }

    private func closeOnQueue() {
        guard phase != .closed else { return }
        phase = .closed
        if countsAsUdpAssociation {
            countsAsUdpAssociation = false
            metricsCollector?.recordUdpAssociationClosed()
        }
        if let udpRelay {
            self.udpRelay = nil
            closeUdpRelay(udpRelay)
        }
        if let pool = openSshPool,
           let worker = openSshWorker,
           relaySentAnyByte,
           !relayReceivedAnyByte,
           relayStartedNs > 0,
           (DispatchTime.now().uptimeNanoseconds &- relayStartedNs) >= 2_000_000_000 {
            pool.recordPostConnectStall(on: worker.port, generation: worker.generation)
        }
        openSshPool = nil
        openSshWorker = nil
        if holdsIPv6Probe {
            holdsIPv6Probe = false
            ipv6Capability.releaseProbeIfCancelled()
        }
        rxBuffer.removeAll(keepingCapacity: false)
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
        if let channel {
            let owningSession = channelSession
            self.channel = nil
            self.channelSession = nil
            Task {
                await channel.close()
                owningSession?.unregister(channel: channel)
            }
        }
        onClose(self, countedAsActiveTcp)
    }
}

/// Lets at most `limit` lines through per window, and reports how many the previous window
/// dropped so the log shows that a burst was cut.
struct LogRateLimiter {
    let limit: Int
    let windowSeconds: TimeInterval
    private var windowStart: Date?
    private var used = 0
    private var suppressed = 0

    init(limit: Int, windowSeconds: TimeInterval) {
        self.limit = limit
        self.windowSeconds = windowSeconds
    }

    /// `log`: whether this line goes through. `suppressedEarlier`: lines dropped in the window
    /// that just ended, reported once, with the first line of a new window.
    mutating func admit(now: Date) -> (log: Bool, suppressedEarlier: Int) {
        var carried = 0
        if windowStart == nil || now.timeIntervalSince(windowStart!) >= windowSeconds {
            carried = suppressed
            windowStart = now
            used = 0
            suppressed = 0
        }
        guard used < limit else {
            suppressed += 1
            return (false, carried)
        }
        used += 1
        return (true, carried)
    }
}

/// Where a datagram came from on the UDP relay, and so where its reply goes.
private struct UdpClient {
    let addr: sockaddr_storage
    let addrLen: socklen_t
    /// The association's own socket, or nil for the shared one.
    let relay: UdpAssociationRelay?
}

/// The UDP relay socket of one SOCKS association. hev connects each UDP session's socket to
/// the port named in the ASSOCIATE reply, so one socket per association tells the server which
/// association a datagram belongs to. Its mutable state is only touched on the server's UDP
/// queue.
final class UdpAssociationRelay: @unchecked Sendable {
    let fd: Int32
    let port: UInt16
    fileprivate var source: DispatchSourceRead?
    /// hev's address for this association, learned from its first datagram.
    fileprivate var peer: Data?
    fileprivate var unansweredDnsQueries = 0
    /// Set once a datagram other than DNS was relayed; such an association keeps its lifetime.
    fileprivate var carriesOtherUdp = false
    /// Counts datagrams received, so a pending close can tell that more arrived.
    fileprivate var activity: UInt64 = 0
    fileprivate var closed = false
    /// Ends the association: closes its control connection.
    fileprivate var onAnswered: (() -> Void)?

    fileprivate init(fd: Int32, port: UInt16, onAnswered: @escaping () -> Void) {
        self.fd = fd
        self.port = port
        self.onAnswered = onAnswered
    }
}
