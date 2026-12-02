import XCTest
import Darwin
import CFNetwork
@testable import SwiftSshVPN

/// Sprint 4 (change set D): disconnect accounting, run and episode identifiers, support
/// bundles, flow-lease draining, website diagnostics, benchmark statistics and UI state.
final class ObservabilityTests: XCTestCase {

    // MARK: - D1: disconnect accounting

    func testEachOutageCountsOneDisconnectHoweverManyCallbacksReportIt() {
        let connected = VPNState.connected(utunName: "utun9", remoteIP: "203.0.113.5", socksPort: 1088)
        let sequence: [VPNState] = [
            .disconnected,
            .connecting("Connecting…"),
            connected,
            .reconnecting("SSH tunnel lost, retrying..."),  // outage 1 starts
            .reconnecting("Attempt #1 in 1s..."),
            .reconnecting("Attempt #2 in 2s..."),
            .error("OpenSSH exited (255)"),                  // same outage, already counted
            .disconnected,
            .connecting("Connecting…"),
            connected,
            .error("Tunnel stopped (stopped)"),               // outage 2
            .disconnected,
            .connecting("Connecting…"),
            connected,
            .disconnected                                     // user disconnect: not an outage
        ]
        var count = 0
        for (old, new) in zip(sequence, sequence.dropFirst()) where VPNManager.isUnplannedDisconnect(from: old, to: new) {
            count += 1
        }
        XCTAssertEqual(count, 2)
        XCTAssertFalse(VPNManager.isUnplannedDisconnect(from: connected, to: connected), "a utun rename is not a disconnect")
    }

    // MARK: - D1: identifiers in events and support bundles

    func testEventsCarryHelperRunAndRecoveryEpisodeAndOldEventsStillDecode() throws {
        let episode = UUID()
        let event = ConnectionEvent(
            category: .pool,
            eventName: "reconnect_start",
            reasonCode: "all_workers_exited",
            attemptId: UUID(),
            poolEpoch: 4,
            helperRunId: "4C1D2E3F-0000-4000-8000-000000000001",
            recoveryEpisodeId: episode
        )
        let data = try JSONEncoder().encode(event)
        let decoded = try JSONDecoder().decode(ConnectionEvent.self, from: data)
        XCTAssertEqual(decoded.recoveryEpisodeId, episode)
        XCTAssertEqual(decoded.helperRunId, "4C1D2E3F-0000-4000-8000-000000000001")

        // Events exported before episodes existed have no such key.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "recoveryEpisodeId")
        let legacy = try JSONDecoder().decode(ConnectionEvent.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(legacy.recoveryEpisodeId)
    }

    func testSupportBundleCarriesRuntimeIdentifiersButNoSecrets() throws {
        let collector = RuntimeMetricsCollector()
        collector.incrementDisconnects()
        let runtime = SupportBundleRuntimeState(
            attemptId: "A1",
            helperRunId: "RUN-1",
            systemKillSwitch: SystemKillSwitchStatus.blocking.description,
            poolEpoch: 7,
            workerGenerations: [.init(port: 20001, generation: 3), .init(port: 20002, generation: 4)],
            recoveryEpisodeId: "EP-1",
            recoveryEpisodeKind: "pool_refresh",
            escalationsInWindow: 1,
            maxEscalationsInWindow: 2,
            escalationWindowSeconds: 120,
            isReconnecting: false,
            isRefreshingPool: true
        )
        let data = try SupportBundleExporter.exportJSON(
            profileName: "Tokyo",
            endpoint: "ubuntu@203.0.113.5:22",
            mode: "Full VPN",
            utunName: "utun9",
            snapshot: collector.buildSnapshot(bytesSent: 0, bytesReceived: 0, workers: []),
            events: [],
            logs: ["[09:00:00] passphrase=hunter2 SSH_ASKPASS_SECRET=topsecret"],
            benchmarks: ["2026-12-02T03:40:24Z VPN tunnel (e2-ubuntu) · latency 137 ms"],
            websiteCheckHistory: ["2026-12-02T04:10:00Z Website checks · Direct (system network) · 10/10 reachable"],
            runtime: runtime
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["benchmarks"] as? [String], ["2026-12-02T03:40:24Z VPN tunnel (e2-ubuntu) · latency 137 ms"])
        XCTAssertEqual(root["websiteCheckHistory"] as? [String], ["2026-12-02T04:10:00Z Website checks · Direct (system network) · 10/10 reachable"])
        let rt = try XCTUnwrap(root["runtime"] as? [String: Any])
        XCTAssertEqual(rt["helperRunId"] as? String, "RUN-1")
        XCTAssertEqual(rt["poolEpoch"] as? Int, 7)
        XCTAssertEqual(rt["systemKillSwitch"] as? String, "blocking")
        XCTAssertEqual(rt["recoveryEpisodeKind"] as? String, "pool_refresh")
        XCTAssertEqual((rt["workerGenerations"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual((root["counters"] as? [String: Any])?["disconnects"] as? Int, 1)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertFalse(text.contains("topsecret"))
    }

    func testKillSwitchStatusDescriptions() {
        XCTAssertEqual(SystemKillSwitchStatus.notRequested.description, "not_requested")
        XCTAssertEqual(SystemKillSwitchStatus.armed.description, "armed")
        XCTAssertEqual(SystemKillSwitchStatus.preservedForSuccessor.description, "preserved_for_successor")
        XCTAssertEqual(SystemKillSwitchStatus.unconfirmed("pfctl -E failed").description, "unconfirmed: pfctl -E failed")
        XCTAssertNil(TunnelHelperClient().diagnosticsRunId, "a client that never started owns no run")
        XCTAssertEqual(TunnelHelperClient().systemKillSwitchStatus, .notRequested)
    }

    // MARK: - D2: draining by the retiring workers' own flow leases

    func testUnrelatedFlowDoesNotDelayRetiredWorkerDrain() {
        let pool = OpenSshPortPool(ports: [21001, 21002])
        let onRetiring = pool.beginFlow(on: 21001)
        pool.replaceAll(ports: [21003])
        let retiredPorts: [UInt16] = [21001, 21002]
        let unrelated = pool.beginFlow(on: 21003)

        XCTAssertEqual(pool.activeFlowCount(onPorts: retiredPorts), 1, "the retiring worker's own flow is counted")
        XCTAssertEqual(pool.registrationGenerations().keys.sorted(), [21001, 21003], "an idle retired port is forgotten at once")

        onRetiring.end()
        XCTAssertEqual(pool.activeFlowCount(onPorts: retiredPorts), 0, "drained although a fresh worker is busy")
        XCTAssertEqual(pool.activeFlowCount(on: 21003), 1)
        XCTAssertEqual(pool.registrationGenerations().keys.sorted(), [21003])
        unrelated.end()
    }

    // MARK: - D3: website diagnostics

    func testWebsiteFailureStageClassification() {
        func urlError(_ code: Int) -> NSError { NSError(domain: NSURLErrorDomain, code: code) }
        XCTAssertEqual(VPNManager.classifyWebsiteFailure(urlError(NSURLErrorCannotFindHost)), .dns)
        XCTAssertEqual(VPNManager.classifyWebsiteFailure(urlError(NSURLErrorTimedOut)), .timeout)
        XCTAssertEqual(VPNManager.classifyWebsiteFailure(urlError(NSURLErrorCannotConnectToHost)), .connect)
        XCTAssertEqual(VPNManager.classifyWebsiteFailure(urlError(NSURLErrorServerCertificateUntrusted)), .tls)
        XCTAssertEqual(VPNManager.classifyWebsiteFailure(urlError(NSURLErrorBadServerResponse)), .http)
        XCTAssertEqual(VPNManager.classifyWebsiteFailure(NSError(domain: kCFErrorDomainCFNetwork as String, code: 310)), .tunnel)
        XCTAssertEqual(VPNManager.classifyWebsiteFailure(NSError(domain: kCFErrorDomainCFNetwork as String, code: 122)), .tunnel)

        XCTAssertTrue(VPNManager.isHeadRejected(405))
        XCTAssertTrue(VPNManager.isHeadRejected(501))
        XCTAssertFalse(VPNManager.isHeadRejected(403))

        let base = URL(string: "https://example.com/")!
        XCTAssertEqual(VPNManager.redirectTarget("https://www.example.com/", from: base), "www.example.com")
        XCTAssertEqual(VPNManager.redirectTarget("/login", from: base), "example.com/login")
        XCTAssertEqual(VPNManager.redirectTarget(nil, from: base), "no Location header")

        XCTAssertEqual(
            VPNManager.websiteStageSummary(dnsMs: nil, connectMs: 88, tlsMs: 92, firstByteMs: 85),
            "connect 88 · TLS 92 · first byte 85 ms"
        )
        XCTAssertNil(VPNManager.websiteStageSummary(dnsMs: nil, connectMs: nil, tlsMs: nil, firstByteMs: nil))
    }

    func testWebsiteProbeAgainstLocalServer() async throws {
        let server = try LocalHttpTestServer()
        let session = VPNManager.diagnosticsSession(socksPort: nil, requestTimeout: 1.5, resourceTimeout: 3)
        defer { session.invalidateAndCancel() }
        func probe(_ path: String, port: UInt16? = nil) async -> WebsiteCheckResult {
            let url = URL(string: "http://127.0.0.1:\(port ?? server.port)\(path)")!
            return await VPNManager.probeWebsite(url: url, host: path, label: path, session: session, timeout: 1.5)
        }

        let ok = await probe("/ok")
        XCTAssertEqual(ok.status, .reachable, ok.detail)
        XCTAssertEqual(ok.httpStatusCode, 200)
        XCTAssertNil(ok.failedStage)

        let noHead = await probe("/nohead")
        XCTAssertEqual(noHead.status, .reachable, noHead.detail)
        XCTAssertEqual(noHead.httpStatusCode, 200)
        XCTAssertTrue(noHead.detail.contains("GET"), noHead.detail)
        XCTAssertEqual(server.requests.filter { $0 == "GET /nohead" }.count, 1, "exactly one GET fallback: \(server.requests)")

        let redirect = await probe("/redirect")
        XCTAssertEqual(redirect.httpStatusCode, 301, "redirects are reported, not followed")
        XCTAssertTrue(redirect.detail.contains("→ example.org/next"), redirect.detail)
        XCTAssertFalse(server.requests.contains("HEAD /next"))

        let bad = await probe("/bad")
        XCTAssertEqual(bad.status, .failed)
        XCTAssertEqual(bad.failedStage, .http)

        let slow = await probe("/slow")
        XCTAssertEqual(slow.status, .failed)
        XCTAssertEqual(slow.failedStage, .timeout, slow.detail)

        let refused = await probe("/ok", port: try LocalHttpTestServer.unusedPort())
        XCTAssertEqual(refused.status, .failed)
        XCTAssertEqual(refused.failedStage, .connect, refused.detail)
    }

    // MARK: - Benchmark statistics

    func testBenchmarkMedianRangeAndTunnelOverhead() {
        XCTAssertEqual(ThroughputBenchmarkResult.median([39.8, 7.2, 28.1]), 28.1)
        XCTAssertEqual(ThroughputBenchmarkResult.median([10, 20]), 15)
        XCTAssertNil(ThroughputBenchmarkResult.median([]))

        var result = ThroughputBenchmarkResult(
            id: UUID(), finishedAt: Date(), path: "VPN tunnel (e2-ubuntu)",
            egressIP: "203.0.113.9", colo: "NRT", latencyMs: 137,
            downloadMbps: 28.1, uploadMbps: 3.8, error: nil
        )
        result.downloadSamplesMbps = [39.8, 7.2, 28.1]
        result.uploadSamplesMbps = [3.1, 5.0, 3.8]
        result.tunnelOpenMs = 135
        result.vpsRoundTripMs = 128
        XCTAssertEqual(
            result.summary,
            "VPN tunnel (e2-ubuntu) · egress 203.0.113.9 (NRT) · latency 137 ms (tunnel open 135 ms, VPS RTT 128 ms) · down 28.1 Mbps (7.2–39.8) · up 3.8 Mbps (3.1–5.0)"
        )
        XCTAssertEqual(result.tunnelOverheadMs, 7)
        XCTAssertEqual(
            result.latencyBreakdown,
            "Network round trip to the VPS 128 ms, opening a tunnel stream 135 ms: the tunnel adds no measurable delay; latency is the network distance to the VPS"
        )

        result.tunnelOpenMs = 200
        XCTAssertEqual(result.tunnelOverheadMs, 72)
        XCTAssertTrue(result.latencyBreakdown?.hasSuffix("the tunnel adds 72 ms beyond the network round trip (SSH or local proxy delay)") == true)

        result.tunnelOpenMs = nil
        result.vpsRoundTripMs = nil
        XCTAssertNil(result.tunnelOverheadMs, "no tunnel measurement with the VPN off")
        XCTAssertNil(result.latencyBreakdown)
        XCTAssertEqual(
            result.summary,
            "VPN tunnel (e2-ubuntu) · egress 203.0.113.9 (NRT) · latency 137 ms · down 28.1 Mbps (7.2–39.8) · up 3.8 Mbps (3.1–5.0)"
        )
    }

    func testTcpConnectTimingAgainstLocalListener() async throws {
        let server = try LocalHttpTestServer()
        let ms = await VPNManager.measureTcpConnectMs(host: "127.0.0.1", port: Int(server.port), attempts: 2)
        withExtendedLifetime(server) {}
        XCTAssertNotNil(ms)
        XCTAssertLessThan(ms ?? .max, 1000)
        let closed = await VPNManager.measureTcpConnectMs(host: "127.0.0.1", port: 1, attempts: 1, timeoutSeconds: 2)
        XCTAssertNil(closed, "a refused port has no round trip")
    }

    func testWebsiteResultsCopyText() {
        let results = [
            WebsiteCheckResult(host: "google.com", label: "Google", status: .reachable, httpStatusCode: 200, latencyMs: 180, detail: "OK · 180ms · connect 60 · TLS 61 · first byte 59 ms"),
            WebsiteCheckResult(host: "x.com", label: "X", status: .failed, httpStatusCode: nil, latencyMs: nil, detail: "Timed out after 8s")
        ]
        XCTAssertEqual(
            WebsiteCheckResult.copyText(results, path: "VPN tunnel (e2-ubuntu)"),
            "Website checks · VPN tunnel (e2-ubuntu) · 1/2 reachable\nOK    google.com  OK · 180ms · connect 60 · TLS 61 · first byte 59 ms\nFAIL  x.com  Timed out after 8s"
        )

        let vpnRun = WebsiteCheckRun(id: UUID(), finishedAt: Date(timeIntervalSince1970: 200), path: "VPN tunnel (e2-ubuntu)", results: results)
        let directRun = WebsiteCheckRun(id: UUID(), finishedAt: Date(timeIntervalSince1970: 100), path: "Direct (system network)", results: [results[0]])
        let copied = WebsiteCheckRun.copyText([vpnRun, directRun]) { "t\(Int($0.timeIntervalSince1970))" }
        XCTAssertEqual(
            copied,
            "t200 Website checks · VPN tunnel (e2-ubuntu) · 1/2 reachable\nOK    google.com  OK · 180ms · connect 60 · TLS 61 · first byte 59 ms\nFAIL  x.com  Timed out after 8s"
                + "\n\n"
                + "t100 Website checks · Direct (system network) · 1/1 reachable\nOK    google.com  OK · 180ms · connect 60 · TLS 61 · first byte 59 ms",
            "every kept run is copied, newest first"
        )
    }

    // MARK: - D4: UI state

    func testPortForwardDraftValidationAndRule() {
        var draft = PortForwardDraft()
        draft.remoteHost = "  10.0.0.5 \n"
        draft.localPort = 18081
        draft.remotePort = 5432
        let rule = draft.makeRule()
        XCTAssertNotNil(rule)
        XCTAssertEqual(rule?.remoteHost, "10.0.0.5")
        XCTAssertEqual(rule?.localPort, 18081)
        XCTAssertEqual(rule?.enabled, true)

        draft.remoteHost = "   "
        XCTAssertFalse(draft.isValid)
        XCTAssertNil(draft.makeRule())
        draft.remoteHost = "db"
        draft.remotePort = 70000
        XCTAssertFalse(draft.isValid)
    }

    func testIdenticalIdleMetricsDoNotProduceANewSnapshot() {
        let collector = RuntimeMetricsCollector()
        let first = collector.buildSnapshot(bytesSent: 10, bytesReceived: 20, workers: [])
        XCTAssertEqual(first, collector.buildSnapshot(bytesSent: 10, bytesReceived: 20, workers: []),
                       "equal snapshots let the sampler skip publishing")
        collector.incrementDisconnects()
        XCTAssertNotEqual(first, collector.buildSnapshot(bytesSent: 10, bytesReceived: 20, workers: []))
    }
}

/// A minimal HTTP/1.1 server on 127.0.0.1 for website-diagnostic tests.
///   /ok        200 for any method
///   /nohead    405 for HEAD, 200 for GET
///   /redirect  301 to https://example.org/next
///   /bad       502
///   /slow      never answers
private final class LocalHttpTestServer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var log: [String] = []

    var requests: [String] { lock.withLock { log } }

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = Self.loopback(port: 0)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        listener = fd
        port = Self.localPort(of: fd)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = Darwin.accept(fd, nil, nil)
                if client < 0 { return }
                Thread.detachNewThread { self?.handle(client) }
            }
        }
    }

    deinit {
        Darwin.close(listener)
    }

    /// A loopback port with nothing listening (bound briefly, then released).
    static func unusedPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var addr = loopback(port: 0)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw POSIXError(.EADDRINUSE) }
        return localPort(of: fd)
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        return addr
    }

    private static func localPort(of fd: Int32) -> UInt16 {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &len) }
        }
        return UInt16(bigEndian: addr.sin_port)
    }

    private func handle(_ client: Int32) {
        defer { Darwin.close(client) }
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while received.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = Darwin.recv(client, &buffer, buffer.count, 0)
            if n <= 0 { return }
            received.append(contentsOf: buffer[0..<n])
        }
        let requestLine = String(decoding: received, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
        let parts = requestLine.split(separator: " ")
        let method = parts.first.map(String.init) ?? ""
        let path = parts.count > 1 ? String(parts[1]) : "/"
        lock.withLock { log.append("\(method) \(path)") }

        let response: String
        switch (method, path) {
        case (_, "/slow"):
            Thread.sleep(forTimeInterval: 5)
            return
        case ("HEAD", "/nohead"):
            response = "HTTP/1.1 405 Method Not Allowed\r\nAllow: GET\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        case (_, "/redirect"):
            response = "HTTP/1.1 301 Moved Permanently\r\nLocation: https://example.org/next\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        case (_, "/bad"):
            response = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        case ("HEAD", _):
            response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\n"
        default:
            response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"
        }
        let bytes = Array(response.utf8)
        _ = bytes.withUnsafeBytes { Darwin.send(client, $0.baseAddress, bytes.count, 0) }
    }
}
