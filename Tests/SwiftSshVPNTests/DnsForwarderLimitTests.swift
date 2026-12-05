import XCTest
import Darwin
@testable import SwiftSshVPN

/// A SOCKS5 server that accepts every CONNECT itself and then answers DNS-over-TCP, standing in
/// for an SSH worker and the resolver behind it.
private final class FakeSocksDnsUpstream {
    enum Mode {
        case answer(after: TimeInterval)
        case silent
    }

    let port: UInt16
    private let listenFd: Int32
    private let lock = NSLock()
    private var mode: Mode
    private var clientFds: [Int32] = []
    private var connectionsByHost: [String: Int] = [:]
    private var queriesReceived = 0
    private var closed = false
    private let replyQueue = DispatchQueue(label: "test.fake-dns.reply")

    init(mode: Mode) throws {
        self.mode = mode
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "FakeSocksDnsUpstream", code: 1) }
        var yes: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 64) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "FakeSocksDnsUpstream", code: 2)
        }
        var name = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        _ = Darwin.fcntl(fd, F_SETFL, Darwin.fcntl(fd, F_GETFL) | O_NONBLOCK)
        self.listenFd = fd
        self.port = UInt16(bigEndian: name.sin_port)
        Thread { [weak self] in self?.acceptLoop() }.start()
    }

    func setMode(_ mode: Mode) {
        lock.withLock { self.mode = mode }
    }

    var queryCount: Int { lock.withLock { queriesReceived } }
    var connectionsPerHost: [String: Int] { lock.withLock { connectionsByHost } }

    func close() {
        let fds: [Int32] = lock.withLock {
            closed = true
            let all = clientFds
            clientFds.removeAll()
            return all
        }
        for fd in fds {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private var isClosed: Bool { lock.withLock { closed } }

    private func acceptLoop() {
        while !isClosed {
            var pfd = pollfd(fd: listenFd, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&pfd, 1, 100) > 0 else { continue }
            let client = Darwin.accept(listenFd, nil, nil)
            guard client >= 0 else { continue }
            _ = Darwin.fcntl(client, F_SETFL, Darwin.fcntl(client, F_GETFL) & ~O_NONBLOCK)
            let accepted: Bool = lock.withLock {
                guard !closed else { return false }
                clientFds.append(client)
                return true
            }
            guard accepted else {
                Darwin.close(client)
                break
            }
            Thread { [weak self] in self?.serve(client) }.start()
        }
        Darwin.close(listenFd)
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress! + got, count - got, 0)
            }
            if n > 0 {
                got += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return buf
    }

    private func serve(_ fd: Int32) {
        guard readExactly(fd, 3) != nil, let head = readExactly(fd, 4) else { return }
        let host: String
        switch head[3] {
        case 0x01:
            guard let a = readExactly(fd, 4) else { return }
            host = a.map(String.init).joined(separator: ".")
        case 0x04:
            guard let a = readExactly(fd, 16) else { return }
            host = a.map { String(format: "%02x", $0) }.joined()
        case 0x03:
            guard let l = readExactly(fd, 1), let name = readExactly(fd, Int(l[0])) else { return }
            host = String(decoding: name, as: UTF8.self)
        default:
            return
        }
        guard readExactly(fd, 2) != nil else { return }
        lock.withLock { connectionsByHost[host, default: 0] += 1 }
        let reply: [UInt8] = [0x05, 0x00, 0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        _ = Darwin.send(fd, reply, reply.count, 0)

        while let lenBytes = readExactly(fd, 2) {
            let length = Int(lenBytes[0]) << 8 | Int(lenBytes[1])
            guard length > 0, let query = readExactly(fd, length) else { return }
            let current: Mode = lock.withLock {
                queriesReceived += 1
                return mode
            }
            guard case .answer(let delay) = current else { continue }
            let response = Self.answer(to: query)
            replyQueue.asyncAfter(deadline: .now() + delay) {
                var framed = [UInt8(response.count >> 8), UInt8(response.count & 0xff)]
                framed.append(contentsOf: response)
                _ = Darwin.send(fd, framed, framed.count, 0)
            }
        }
    }

    /// One A record (203.0.113.7, TTL 60) for the query's single question.
    static func answer(to query: [UInt8]) -> [UInt8] {
        var out = [query[0], query[1], 0x81, 0x80, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]
        out.append(contentsOf: query[12...])
        out.append(contentsOf: [0xc0, 0x0c, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3c, 0x00, 0x04, 203, 0, 113, 7])
        return out
    }
}

/// A UDP client speaking to the SOCKS server's UDP relay the way hev does.
private final class DnsRelayClient {
    struct Reply {
        let txid: UInt16
        let rcode: UInt8
        let answers: Int
        let after: TimeInterval
    }

    private let fd: Int32
    private let socksPort: UInt16
    private var relayPort: UInt16 = 0
    private var controlFd: Int32 = -1
    private let startedAt = Date()

    /// Opens a UDP association on the SOCKS server at `socksPort`, as hev does, and keeps its
    /// control connection open.
    init(socksPort: UInt16) throws {
        self.socksPort = socksPort
        fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        var tv = timeval(tv_sec: 0, tv_usec: 100_000)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        try associate()
    }

    deinit {
        Darwin.close(fd)
        if controlFd >= 0 { Darwin.close(controlFd) }
    }

    /// Opens a new association, as hev does for a datagram after the last one ended.
    func associate() throws {
        if controlFd >= 0 { Darwin.close(controlFd) }
        let ctrl = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        controlFd = ctrl
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = socksPort.bigEndian
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(ctrl, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            throw NSError(domain: "DnsRelayClient", code: 0, userInfo: [NSLocalizedDescriptionKey: "connect failed"])
        }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        Darwin.setsockopt(ctrl, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let greeting: [UInt8] = [0x05, 0x01, 0x00]
        _ = Darwin.send(ctrl, greeting, greeting.count, 0)
        var method = [UInt8](repeating: 0, count: 2)
        guard Darwin.recv(ctrl, &method, 2, MSG_WAITALL) == 2, method == [0x05, 0x00] else {
            throw NSError(domain: "DnsRelayClient", code: 1, userInfo: [NSLocalizedDescriptionKey: "SOCKS greeting failed"])
        }
        // hev's request names no address (0.0.0.0:0).
        let request: [UInt8] = [0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        _ = Darwin.send(ctrl, request, request.count, 0)
        var reply = [UInt8](repeating: 0, count: 10)
        guard Darwin.recv(ctrl, &reply, reply.count, MSG_WAITALL) == 10, reply[1] == 0x00 else {
            throw NSError(domain: "DnsRelayClient", code: 2, userInfo: [NSLocalizedDescriptionKey: "UDP ASSOCIATE failed"])
        }
        relayPort = UInt16(reply[8]) << 8 | UInt16(reply[9])
    }

    /// Seconds until the server closed the association's control connection, or nil if it was
    /// still open after `timeout`.
    func controlClosed(within timeout: TimeInterval) -> TimeInterval? {
        let start = Date()
        var buf = [UInt8](repeating: 0, count: 16)
        while Date().timeIntervalSince(start) < timeout {
            var pfd = pollfd(fd: controlFd, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&pfd, 1, 50) > 0 else { continue }
            if Darwin.recv(controlFd, &buf, buf.count, 0) <= 0 {
                return Date().timeIntervalSince(start)
            }
        }
        return nil
    }

    static func query(txid: UInt16, name: String) -> Data {
        var packet = Data([UInt8(txid >> 8), UInt8(txid & 0xff), 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        for label in name.split(separator: ".") {
            packet.append(UInt8(label.utf8.count))
            packet.append(contentsOf: Array(label.utf8))
        }
        packet.append(contentsOf: [0x00, 0x00, 0x01, 0x00, 0x01])
        return packet
    }

    func send(txid: UInt16, name: String) {
        // SOCKS5 UDP header for 1.1.1.1:53.
        var datagram = Data([0x00, 0x00, 0x00, 0x01, 1, 1, 1, 1, 0x00, 53])
        datagram.append(Self.query(txid: txid, name: name))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = relayPort.bigEndian
        _ = datagram.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, raw.baseAddress, datagram.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// Collects replies until `count` have arrived or `timeout` passes.
    func receive(count: Int, timeout: TimeInterval) -> [Reply] {
        var replies: [Reply] = []
        let end = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 2048)
        while replies.count < count && Date() < end {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            guard n >= 10 + 12 else { continue }
            let dns = Array(buf[10..<n])
            replies.append(Reply(
                txid: UInt16(dns[0]) << 8 | UInt16(dns[1]),
                rcode: dns[3] & 0x0f,
                answers: Int(dns[6]) << 8 | Int(dns[7]),
                after: Date().timeIntervalSince(startedAt)
            ))
        }
        return replies
    }
}

final class DnsForwarderLimitTests: XCTestCase {
    private func freeLoopbackPort() throws -> UInt16 {
        let fd = try Socks5Dialer.createLoopbackListener(port: 0)
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        Darwin.close(fd)
        return UInt16(bigEndian: bound.sin_port)
    }

    /// `linger` nil keeps each association for its lifetime, so a test can send many queries
    /// on one; the default is what the app uses.
    private func makeServer(
        workerPort: UInt16,
        deadline: TimeInterval,
        pending: DnsPendingQueries = DnsPendingQueries(),
        linger: TimeInterval? = nil,
        metrics: RuntimeMetricsCollector? = nil
    ) throws -> (Socks5Server, DnsRelayClient) {
        let server = Socks5Server(
            port: try freeLoopbackPort(),
            transport: .openSsh(pool: OpenSshPortPool(ports: [workerPort]), log: { _ in }),
            dnsQueryDeadline: deadline,
            dnsPending: pending,
            dnsAssociationLinger: linger,
            metricsCollector: metrics
        )
        try server.start()
        return (server, try DnsRelayClient(socksPort: server.port))
    }

    // MARK: - Pending-question limits

    func testPendingQueriesCapQuestionsAndWaitersAndIgnoreStaleFailures() {
        let pending = DnsPendingQueries(maxQuestions: 2, maxWaitersPerQuestion: 3)
        let a = DnsRelayClient.query(txid: 1, name: "a.example")
        let b = DnsRelayClient.query(txid: 2, name: "b.example")
        let c = DnsRelayClient.query(txid: 3, name: "c.example")

        guard case .forward(let tokenA) = pending.join(query: a, onResolved: { _ in }) else {
            return XCTFail("the first asker forwards")
        }
        XCTAssertEqual(pending.join(query: a, onResolved: { _ in }), .joined)
        XCTAssertEqual(pending.join(query: a, onResolved: { _ in }), .joined)
        XCTAssertEqual(pending.join(query: a, onResolved: { _ in }), .overloaded, "a fourth waiter exceeds the per-question cap")
        guard case .forward = pending.join(query: b, onResolved: { _ in }) else {
            return XCTFail("a second question fits")
        }
        XCTAssertEqual(pending.join(query: c, onResolved: { _ in }), .overloaded, "a third question exceeds the cap")
        XCTAssertEqual(pending.join(query: Data([0x00, 0x01]), onResolved: { _ in }), .invalid)
        XCTAssertEqual(pending.snapshot().questions, 2)

        // A late failure from an earlier forward must not end a newer one.
        var failures = 0
        pending.resolve(query: a, response: Data(FakeSocksDnsUpstream.answer(to: Array(a))))
        guard case .forward(let tokenA2) = pending.join(query: a, onResolved: { failures += $0 == nil ? 1 : 0 }) else {
            return XCTFail("a new forward after the answer")
        }
        XCTAssertNotEqual(tokenA, tokenA2)
        XCTAssertEqual(pending.fail(query: a, token: tokenA), 0)
        XCTAssertEqual(failures, 0)
        XCTAssertEqual(pending.fail(query: a, token: tokenA2), 1)
        XCTAssertEqual(failures, 1)

        pending.failAll()
        XCTAssertEqual(pending.snapshot().questions, 0)
    }

    // MARK: - Through the production pool

    func testSlowResolverGetsServfailAtTheDeadline() throws {
        let upstream = try FakeSocksDnsUpstream(mode: .silent)
        defer { upstream.close() }
        let (server, client) = try makeServer(workerPort: upstream.port, deadline: 0.6)
        defer { server.stop() }

        client.send(txid: 0x1111, name: "slow.example")
        let replies = client.receive(count: 1, timeout: 3)
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies.first?.txid, 0x1111)
        XCTAssertEqual(replies.first?.rcode, 2, "SERVFAIL")
        XCTAssertGreaterThanOrEqual(replies.first?.after ?? 0, 0.5)
        XCTAssertLessThan(replies.first?.after ?? 99, 2.0)
        XCTAssertEqual(upstream.queryCount, 1, "no retry once the deadline has passed")
    }

    func testDeadWorkerGetsServfailWithoutWaitingForTheDeadline() throws {
        let deadPort = try freeLoopbackPort()
        let (server, client) = try makeServer(workerPort: deadPort, deadline: 4)
        defer { server.stop() }

        client.send(txid: 0x2222, name: "dead.example")
        let replies = client.receive(count: 1, timeout: 3)
        XCTAssertEqual(replies.first?.txid, 0x2222)
        XCTAssertEqual(replies.first?.rcode, 2)
        XCTAssertLessThan(replies.first?.after ?? 99, 2.0, "failed dials end the query before its deadline")
    }

    func testFloodOfUniqueQueriesIsBoundedAndRecovers() throws {
        let upstream = try FakeSocksDnsUpstream(mode: .silent)
        defer { upstream.close() }
        let (server, client) = try makeServer(
            workerPort: upstream.port,
            deadline: 1.0,
            pending: DnsPendingQueries(maxQuestions: 8, maxWaitersPerQuestion: 32)
        )
        defer { server.stop() }

        for i in 0..<20 {
            client.send(txid: UInt16(0x3000 + i), name: "flood\(i).example")
        }
        let replies = client.receive(count: 20, timeout: 3)
        XCTAssertEqual(replies.count, 20, "every query gets an answer")
        XCTAssertTrue(replies.allSatisfy { $0.rcode == 2 })
        XCTAssertGreaterThanOrEqual(replies.filter { $0.after < 0.5 }.count, 12, "queries over the cap are refused at once")
        XCTAssertLessThanOrEqual(upstream.queryCount, 8)
        let perHost = upstream.connectionsPerHost
        XCTAssertTrue(perHost.values.allSatisfy { $0 <= DnsTcpPoolLimits.maxConnectionsPerHost }, "\(perHost)")

        // Once the load is gone, a new question is answered normally.
        upstream.setMode(.answer(after: 0.05))
        let sentAt = Date()
        client.send(txid: 0x3999, name: "after-flood.example")
        let after = client.receive(count: 1, timeout: 2)
        XCTAssertEqual(after.first?.txid, 0x3999)
        XCTAssertEqual(after.first?.rcode, 0)
        XCTAssertEqual(after.first?.answers, 1)
        XCTAssertLessThan(Date().timeIntervalSince(sentAt), 1.0)
    }

    func testDuplicateQueriesShareOneForwardAndExtraWaitersAreRefused() throws {
        let upstream = try FakeSocksDnsUpstream(mode: .answer(after: 0.3))
        defer { upstream.close() }
        let (server, client) = try makeServer(
            workerPort: upstream.port,
            deadline: 3,
            pending: DnsPendingQueries(maxQuestions: 256, maxWaitersPerQuestion: 32)
        )
        defer { server.stop() }

        for i in 0..<40 {
            client.send(txid: UInt16(0x4000 + i), name: "same.example")
        }
        let replies = client.receive(count: 40, timeout: 3)
        XCTAssertEqual(replies.count, 40)
        let answered = replies.filter { $0.rcode == 0 }
        let refused = replies.filter { $0.rcode == 2 }
        XCTAssertEqual(answered.count, 32)
        XCTAssertEqual(refused.count, 8)
        XCTAssertTrue(answered.allSatisfy { $0.answers == 1 })
        XCTAssertEqual(Set(replies.map(\.txid)).count, 40, "each client gets its own transaction ID back")
        XCTAssertEqual(upstream.queryCount, 1, "identical questions are forwarded once")
    }

    func testKillSwitchResetEndsWaitingQueriesAtOnce() throws {
        let upstream = try FakeSocksDnsUpstream(mode: .silent)
        defer { upstream.close() }
        let (server, client) = try makeServer(workerPort: upstream.port, deadline: 5)
        defer { server.stop() }

        client.send(txid: 0x5555, name: "reset.example")
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(upstream.queryCount, 1)
        server.setKillSwitchBlocking(true)
        let replies = client.receive(count: 1, timeout: 2)
        XCTAssertEqual(replies.first?.txid, 0x5555)
        XCTAssertEqual(replies.first?.rcode, 2)
        XCTAssertLessThan(replies.first?.after ?? 99, 2.0, "well before the 5 s deadline")

        // Engaging the kill switch ended the association; hev opens a new one for the next
        // query. While blocking, queries are refused by policy without reaching the resolver,
        // after `killSwitchDnsAnswerDelay`.
        try client.associate()
        let sentAt = Date()
        client.send(txid: 0x5556, name: "blocked.example")
        let blocked = client.receive(count: 1, timeout: 3)
        XCTAssertEqual(blocked.first?.rcode, 2)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(sentAt), Socks5Server.killSwitchDnsAnswerDelay - 0.1)
        XCTAssertEqual(upstream.queryCount, 1)
    }

    // MARK: - Association lifecycle (round 8b)

    /// Round 8b: hev opens one association per DNS query, and the server kept each for 10 s.
    /// Each association now has its own relay socket and ends once its answer is out.
    func testAssociationEndsOnceItsDnsAnswerIsSent() throws {
        let upstream = try FakeSocksDnsUpstream(mode: .answer(after: 0.05))
        defer { upstream.close() }
        let metrics = RuntimeMetricsCollector()
        let (server, client) = try makeServer(
            workerPort: upstream.port,
            deadline: 3,
            linger: Socks5Server.defaultDnsAssociationLinger,
            metrics: metrics
        )
        defer { server.stop() }

        client.send(txid: 0x6001, name: "one.example")
        let replies = client.receive(count: 1, timeout: 2)
        XCTAssertEqual(replies.first?.txid, 0x6001)
        XCTAssertEqual(replies.first?.rcode, 0)
        XCTAssertEqual(replies.first?.answers, 1)

        let closedAfter = client.controlClosed(within: 3)
        XCTAssertNotNil(closedAfter, "the association must end once its answer is out, not after 10 s")
        XCTAssertLessThan(closedAfter ?? 99, 1.5)
        let snap = metrics.buildSnapshot(bytesSent: 0, bytesReceived: 0, workers: [])
        XCTAssertEqual(snap.udpAssociationsEndedAfterAnswer, 1)
        XCTAssertEqual(snap.udpAssociationsOpen, 0)
    }

    /// A second query on the same flow soon after the first (an AAAA after its A) keeps the
    /// association open until it is answered too.
    func testQueryDuringTheLingerKeepsTheAssociationOpen() throws {
        let upstream = try FakeSocksDnsUpstream(mode: .answer(after: 0.05))
        defer { upstream.close() }
        let (server, client) = try makeServer(workerPort: upstream.port, deadline: 3, linger: 0.5)
        defer { server.stop() }

        client.send(txid: 0x6101, name: "a.example")
        XCTAssertEqual(client.receive(count: 1, timeout: 2).first?.txid, 0x6101)
        client.send(txid: 0x6102, name: "b.example")
        let second = client.receive(count: 1, timeout: 2)
        XCTAssertEqual(second.first?.txid, 0x6102, "the association was still open for the second query")
        XCTAssertEqual(second.first?.answers, 1)
        XCTAssertNotNil(client.controlClosed(within: 3), "and ends after the last answer")
    }

    /// Round 8b: answered SERVFAIL at once under the kill switch, clients asked again at once,
    /// about 100 times a second. The answer now waits, and a query whose wait outlasts the
    /// kill switch is forwarded instead.
    func testKillSwitchAnswerWaitsAndIsForwardedIfTheKillSwitchLifts() throws {
        let upstream = try FakeSocksDnsUpstream(mode: .answer(after: 0.05))
        defer { upstream.close() }
        let (server, client) = try makeServer(workerPort: upstream.port, deadline: 3)
        defer { server.stop() }
        server.setKillSwitchBlocking(true)
        try client.associate()

        client.send(txid: 0x6201, name: "lifted.example")
        Thread.sleep(forTimeInterval: 0.1)
        server.setKillSwitchBlocking(false)
        let replies = client.receive(count: 1, timeout: 3)
        XCTAssertEqual(replies.first?.txid, 0x6201)
        XCTAssertEqual(replies.first?.rcode, 0, "forwarded once the kill switch lifted")
        XCTAssertEqual(replies.first?.answers, 1)
        XCTAssertEqual(upstream.queryCount, 1)
    }
}
