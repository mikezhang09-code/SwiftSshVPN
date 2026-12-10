import XCTest
@testable import SwiftSshVPN

final class TunnelSupervisorTests: XCTestCase {
    private final class FakeWorkerHandle: TunnelWorkerHandle, @unchecked Sendable {
        let workerId = UUID()
        let socksPort: UInt16
        var controlSocketPath: String?
        private let lock = NSLock()
        private var _isRunning: Bool
        private(set) var stopCallCount = 0
        var lastErrorLine: String?
        var onUnexpectedExit: ((Int32) -> Void)?

        init(port: UInt16, isRunning: Bool = true) {
            self.socksPort = port
            self._isRunning = isRunning
        }

        var isRunning: Bool {
            lock.withLock { _isRunning }
        }

        func simulateCrash(code: Int32 = 255) {
            lock.withLock { _isRunning = false }
            onUnexpectedExit?(code)
        }

        func stop() {
            lock.withLock {
                _isRunning = false
                stopCallCount += 1
            }
        }
    }

    @MainActor
    func testSupervisorInitialPoolAndBringUpExitReconciliation() {
        let supervisor = TunnelSupervisor()
        let attemptId = UUID()
        supervisor.beginAttempt(id: attemptId)
        let epoch = supervisor.poolEpoch

        let w1 = FakeWorkerHandle(port: 40001)
        let w2 = FakeWorkerHandle(port: 40002)
        supervisor.registerLaunchingWorker(handle: w1, attemptId: attemptId, epoch: epoch, isPrimary: true)
        supervisor.registerLaunchingWorker(handle: w2, attemptId: attemptId, epoch: epoch, isPrimary: false)

        // w2 dies during bring-up before ready/connected
        let exited = supervisor.handleWorkerExit(
            workerId: w2.workerId,
            attemptId: attemptId,
            epoch: epoch,
            port: w2.socksPort,
            code: 255
        )
        XCTAssertEqual(exited?.lifecycle, .exited)
        XCTAssertTrue(supervisor.markWorkerReady(workerId: w1.workerId, attemptId: attemptId, epoch: epoch))
        XCTAssertFalse(supervisor.markWorkerReady(workerId: w2.workerId, attemptId: attemptId, epoch: epoch))
        supervisor.markConnected()

        XCTAssertEqual(supervisor.activePorts, [40001])
        XCTAssertEqual(supervisor.missingWorkerCount(targetPoolSize: 2), 1)

        // If w1 dies silently before reconcile runs, reconcileDeadWorkers drops it instead of counting it alive
        w1.simulateCrash()
        let removed = supervisor.reconcileDeadWorkers()
        XCTAssertEqual(removed.map(\.port), [40001])
        XCTAssertTrue(supervisor.activePorts.isEmpty)
    }

    @MainActor
    func testSupervisorStaleCallbackWithReusedPortIsIgnored() {
        let supervisor = TunnelSupervisor()
        let attempt1 = UUID()
        supervisor.beginAttempt(id: attempt1)

        let oldWorker = FakeWorkerHandle(port: 41000)
        supervisor.registerLaunchingWorker(handle: oldWorker, attemptId: attempt1, epoch: supervisor.poolEpoch, isPrimary: true)
        XCTAssertTrue(supervisor.markWorkerReady(workerId: oldWorker.workerId, attemptId: attempt1, epoch: supervisor.poolEpoch))
        let oldEpoch = supervisor.poolEpoch

        // Refresh replaces pool with new worker that happens to reuse port 41000
        let replacement = FakeWorkerHandle(port: 41000)
        let swap = supervisor.installReplacementPool(newHandles: [replacement], attemptId: attempt1)
        XCTAssertNotNil(swap)
        XCTAssertEqual(swap?.retired.count, 1)

        // Late exit from oldWorker must NOT remove replacement even though attemptId & port match
        let accepted = supervisor.handleWorkerExit(
            workerId: oldWorker.workerId,
            attemptId: attempt1,
            epoch: oldEpoch,
            port: 41000,
            code: 255
        )
        XCTAssertNil(accepted)
        XCTAssertEqual(supervisor.activePorts, [41000])
        XCTAssertEqual(supervisor.activeWorkerIds, [replacement.workerId])
    }

    @MainActor
    func testSupervisorMultipleExitsAndManualDisconnectStopAllHandles() {
        let supervisor = TunnelSupervisor()
        let attempt = UUID()
        supervisor.beginAttempt(id: attempt)
        let epoch = supervisor.poolEpoch

        let w1 = FakeWorkerHandle(port: 42001)
        let w2 = FakeWorkerHandle(port: 42002)
        let w3 = FakeWorkerHandle(port: 42003)
        for (i, w) in [w1, w2, w3].enumerated() {
            supervisor.registerLaunchingWorker(handle: w, attemptId: attempt, epoch: epoch, isPrimary: i == 0)
            XCTAssertTrue(supervisor.markWorkerReady(workerId: w.workerId, attemptId: attempt, epoch: epoch))
        }
        supervisor.markConnected()

        // Two simultaneous exits leave 1 live worker and 2 missing
        XCTAssertNotNil(supervisor.handleWorkerExit(workerId: w1.workerId, attemptId: attempt, epoch: epoch, port: w1.socksPort, code: 255))
        XCTAssertNotNil(supervisor.handleWorkerExit(workerId: w2.workerId, attemptId: attempt, epoch: epoch, port: w2.socksPort, code: 255))
        XCTAssertEqual(supervisor.activePorts, [42003])
        XCTAssertEqual(supervisor.missingWorkerCount(targetPoolSize: 3), 2)

        supervisor.resetToIdle()
        XCTAssertEqual(w3.stopCallCount, 1)
        XCTAssertTrue(supervisor.activePorts.isEmpty)
        XCTAssertEqual(supervisor.phase, .idle)
    }

    @MainActor
    func testSupervisorRetireWorkersImmediateWhenIdle() {
        let supervisor = TunnelSupervisor()
        let w1 = FakeWorkerHandle(port: 43001)
        var recordedRemaining: Int?
        supervisor.retireWorkers([w1], activeFlowCount: { 0 }, graceSeconds: 1.5) { remaining in
            recordedRemaining = remaining
        }
        XCTAssertEqual(w1.stopCallCount, 1)
        XCTAssertEqual(recordedRemaining, 0)
    }

    func testRouteFingerprintAndDebouncerPolicy() {
        let a = NetworkPathSnapshot(isUp: true, interfaces: ["en0"], routeFingerprint: "en0/192.168.110.1")
        let b = NetworkPathSnapshot(isUp: true, interfaces: ["en0"], routeFingerprint: "en0/172.20.10.1")
        let c = NetworkPathSnapshot(isUp: true, interfaces: ["en0"], routeFingerprint: "en0/172.20.10.1")
        XCTAssertTrue(NetworkPathSnapshot.requiresWorkerRefresh(from: a, to: b))
        XCTAssertFalse(NetworkPathSnapshot.requiresWorkerRefresh(from: b, to: c))

        var debouncer = NetworkPathDebouncer(debounceSeconds: 0.6, cooldownSeconds: 2.0)
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(debouncer.delayBeforeTrigger(now: t0), 0.6, accuracy: 0.001)
        XCTAssertEqual(debouncer.delayBeforeTrigger(now: t0, forceImmediate: true), 0, accuracy: 0.001)
        debouncer.markTriggered(at: t0)
        // Half a second later cooldown still has 1.5s left
        XCTAssertEqual(debouncer.delayBeforeTrigger(now: t0.addingTimeInterval(0.5)), 1.5, accuracy: 0.001)
        XCTAssertEqual(debouncer.delayBeforeTrigger(now: t0.addingTimeInterval(3.0)), 0.6, accuracy: 0.001)
    }

    func testDnsPortSelectsHealthyLeastLoadedWorker() {
        let pool = OpenSshPortPool(ports: [5001, 5002, 5003])
        // When all are idle & healthy, avoids primary index 0 tie-break
        XCTAssertEqual(pool.dnsPort(), 5002)

        // When 5002 accumulates failures and reaches quarantine, skips 5002 and chooses healthy idle 5003
        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            pool.recordDialFailure(on: 5002)
        }
        XCTAssertEqual(pool.dnsPort(), 5003)

        // When both secondaries are quarantined or busy, picks healthy idle primary 5001
        let lease5003 = pool.beginFlow(on: 5003)
        defer { lease5003.end() }
        XCTAssertEqual(pool.dnsPort(), 5001)
    }

    func testErrorClassifierRedactionMetricsAndSupportBundleExport() throws {
        XCTAssertEqual(OpenSshErrorClassifier.classify(stderr: "Permission denied (publickey)."), "auth_failed")
        XCTAssertEqual(OpenSshErrorClassifier.classify(stderr: "Host key verification failed."), "host_key_failed")
        XCTAssertEqual(OpenSshErrorClassifier.classify(stderr: "ssh: connect to host 1.2.3.4 port 22: Can't assign requested address"), "address_not_available")

        let scrubbed = ConnectionEvent.redactSensitiveTokens("SSH_ASKPASS_SECRET=supersecret password=hunter2 ok")
        XCTAssertFalse(scrubbed.contains("supersecret"))
        XCTAssertFalse(scrubbed.contains("hunter2"))

        let buffer = EventRingBuffer(capacity: 3)
        for i in 1...5 {
            buffer.append(ConnectionEvent(category: .pool, eventName: "ev\(i)", reasonCode: "r\(i)", attemptId: UUID()))
        }
        XCTAssertEqual(buffer.snapshot().map(\.eventName), ["ev3", "ev4", "ev5"])

        let collector = RuntimeMetricsCollector()
        collector.incrementReconnectAttempts()
        collector.incrementSuccessfulRecoveries()
        collector.recordDnsQuery(cacheHit: true)
        collector.recordDnsQuery(cacheHit: false)
        let snap = collector.buildSnapshot(bytesSent: 1024, bytesReceived: 2048, workers: [])
        XCTAssertEqual(snap.reconnectAttempts, 1)
        XCTAssertEqual(snap.successfulRecoveries, 1)
        XCTAssertEqual(snap.dnsQueries, 2)
        XCTAssertEqual(snap.dnsCacheHits, 1)

        let data = try SupportBundleExporter.exportJSON(
            profileName: "Tokyo",
            endpoint: "ubuntu@1.2.3.4:22",
            mode: "Full VPN",
            utunName: "utun8",
            snapshot: snap,
            events: buffer.snapshot(),
            logs: ["[12:00:00] password=mysecret connected"]
        )
        let jsonText = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(jsonText.contains("\"reconnectAttempts\" : 1"))
        XCTAssertFalse(jsonText.contains("mysecret"))
    }

    func testAreAllWorkersQuarantined() {
        let t0 = Date()
        let empty = OpenSshPortPool(ports: [])
        XCTAssertFalse(empty.areAllWorkersQuarantined(now: t0))

        let pool = OpenSshPortPool(ports: [5101, 5102])
        XCTAssertFalse(pool.areAllWorkersQuarantined(now: t0))

        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            pool.recordDialFailure(on: 5101, now: t0)
        }
        XCTAssertFalse(pool.areAllWorkersQuarantined(now: t0))

        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            pool.recordDialFailure(on: 5102, now: t0)
        }
        XCTAssertTrue(pool.areAllWorkersQuarantined(now: t0))

        pool.recordDialSuccess(on: 5101)
        XCTAssertFalse(pool.areAllWorkersQuarantined(now: t0))

        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            pool.recordDialFailure(on: 5101, now: t0)
        }
        XCTAssertTrue(pool.areAllWorkersQuarantined(now: t0))
        let expired = t0.addingTimeInterval(OpenSshPortPool.quarantineSeconds + 1)
        XCTAssertFalse(pool.areAllWorkersQuarantined(now: expired))
    }

    func testShouldEscalateStalledPool() {
        XCTAssertFalse(VPNManager.shouldEscalateStalledPool(respawnAttempts: 1, allWorkersQuarantined: true, autoReconnect: true))
        XCTAssertFalse(VPNManager.shouldEscalateStalledPool(respawnAttempts: 2, allWorkersQuarantined: false, autoReconnect: true))
        XCTAssertFalse(VPNManager.shouldEscalateStalledPool(respawnAttempts: 3, allWorkersQuarantined: true, autoReconnect: false))
        XCTAssertTrue(VPNManager.shouldEscalateStalledPool(respawnAttempts: 2, allWorkersQuarantined: true, autoReconnect: true))
    }

    func testVPNProfileTrimsHostnameAndUsernameOnDecode() throws {
        let json = """
        {
          "name": "  Tokyo VPS ",
          "hostname": " 35.207.22.72 \\n",
          "port": 22,
          "username": " ubuntu "
        }
        """
        let profile = try JSONDecoder().decode(VPNProfile.self, from: Data(json.utf8))
        XCTAssertEqual(profile.name, "Tokyo VPS")
        XCTAssertEqual(profile.hostname, "35.207.22.72")
        XCTAssertEqual(profile.username, "ubuntu")
    }

    func testParseRouteOutputAndExpensivePathDetection() {
        let macosRoute = """
           route to: default
        destination: default
               mask: default
            gateway: 172.20.10.1
          interface: en0
              flags: <UP,GATEWAY,DONE,STATIC,PRCLONING,GLOBAL>
        """
        XCTAssertEqual(NetworkPathSnapshot.parseRouteOutput(macosRoute), "en0/172.20.10.1")

        let noGatewayRoute = """
           route to: default
          interface: utun4
        """
        XCTAssertEqual(NetworkPathSnapshot.parseRouteOutput(noGatewayRoute), "utun4")
        XCTAssertNil(NetworkPathSnapshot.parseRouteOutput("route: writing to routing socket: not in table"))

        let wifiHome = NetworkPathSnapshot(isUp: true, interfaces: ["en0"], isExpensive: false, routeFingerprint: "en0/192.168.1.1")
        let wifiOfficeSameIface = NetworkPathSnapshot(isUp: true, interfaces: ["en0"], isExpensive: false, routeFingerprint: "en0/10.0.0.1")
        let hotspotSameIface = NetworkPathSnapshot(isUp: true, interfaces: ["en0"], isExpensive: true, routeFingerprint: nil)
        XCTAssertTrue(NetworkPathSnapshot.requiresWorkerRefresh(from: wifiHome, to: wifiOfficeSameIface))
        XCTAssertTrue(NetworkPathSnapshot.requiresWorkerRefresh(from: wifiHome, to: hotspotSameIface))
        XCTAssertFalse(NetworkPathSnapshot.requiresWorkerRefresh(from: wifiHome, to: wifiHome))
    }

    /// Round 18: the backup VPS reset the handshake and the app stopped trying.
    func testAFailoverGoesOnWhenTheBackupCannotBeReached() {
        let reset = "SSH handshake failed: LIBSSH2_ERROR_SOCKET_RECV"
        XCTAssertEqual((0..<9).map { VPNManager.failoverRetryDelay(failures: $0, reason: reset) }, [2, 4, 8, 12, 20, 30, 45, 60, 60])
        XCTAssertNotNil(VPNManager.failoverRetryDelay(
            failures: 0, reason: "Timed out after 30 s waiting for the SSH handshake with 192.0.2.1:22; the network may not be carrying SSH to this server"
        ))
        XCTAssertNil(VPNManager.failoverRetryDelay(failures: 0, reason: "Host key mismatch detected for server"))
        XCTAssertNil(VPNManager.failoverRetryDelay(failures: 0, reason: "User cancelled prompt"))
    }

    func testClassifyLibsshFailure() {
        XCTAssertEqual(
            VPNManager.classifyLibsshFailure(reason: "Host key mismatch detected for server"),
            .hostKeyMismatch
        )
        XCTAssertEqual(
            VPNManager.classifyLibsshFailure(reason: "Host key verification cancelled or failed"),
            .hostKeyMismatch
        )
        XCTAssertEqual(
            VPNManager.classifyLibsshFailure(reason: "User cancelled prompt"),
            .userCancelled
        )
        XCTAssertEqual(
            VPNManager.classifyLibsshFailure(reason: "Permission denied (publickey)"),
            .authenticationFailed
        )
        XCTAssertEqual(
            VPNManager.classifyLibsshFailure(reason: "CSSH reconnect timed out after 90s"),
            .timedOut
        )
        XCTAssertEqual(
            VPNManager.classifyLibsshFailure(reason: "Connection reset by peer"),
            .networkFailure
        )
    }

    func testDialFailureClassificationDoesNotQuarantineDestinationRefusals() {
        let t0 = Date()
        let pool = OpenSshPortPool(ports: [5201, 5202])

        for _ in 0..<10 {
            let k1 = pool.recordDialFailure(
                on: 5201,
                error: Socks5DialError.remoteRejected(replyCode: 5, message: "refused"),
                now: t0
            )
            let k2 = pool.recordDialFailure(
                on: 5202,
                error: Socks5DialError.remoteRejected(replyCode: 4, message: "host unreachable"),
                now: t0
            )
            XCTAssertEqual(k1, .remoteRejection)
            XCTAssertEqual(k2, .remoteRejection)
            XCTAssertFalse(k1.shouldRetryAlternateWorker)
        }
        XCTAssertFalse(pool.isQuarantined(5201, now: t0))
        XCTAssertFalse(pool.isQuarantined(5202, now: t0))
        XCTAssertFalse(pool.areAllWorkersQuarantined(now: t0))
        XCTAssertFalse(pool.areAllWorkersSuspectingBlackhole(now: t0))
        XCTAssertEqual(pool.workerHealth(on: 5201)?.remoteRejections, 10)

        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            _ = pool.recordDialFailure(on: 5201, error: Socks5DialError.timedOut(message: "timeout"), now: t0)
            _ = pool.recordDialFailure(on: 5202, error: Socks5DialError.timedOut(message: "timeout"), now: t0)
        }
        XCTAssertFalse(pool.areAllWorkersQuarantined(now: t0), "ambiguous timeouts alone must not quarantine workers")
        XCTAssertTrue(pool.areAllWorkersSuspectingBlackhole(now: t0), "all workers timing out should trigger an independent probe")

        pool.recordDialSuccess(on: 5201)
        XCTAssertFalse(pool.areAllWorkersSuspectingBlackhole(now: t0))

        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            _ = pool.recordDialFailure(on: 5201, error: Socks5DialError.localWorkerConnectFailed(code: 61, message: "conn refused"), now: t0)
            _ = pool.recordDialFailure(on: 5202, error: Socks5DialError.socksProtocolFailed(message: "bad greeting"), now: t0)
        }
        XCTAssertTrue(pool.areAllWorkersQuarantined(now: t0))
    }

    func testPoolEscalationBudgetEnforcesCooldownAndWindowLimit() {
        var budget = PoolEscalationBudget(cooldownSeconds: 20, windowSeconds: 120, maxEscalationsInWindow: 2)
        let t0 = Date(timeIntervalSince1970: 1000)

        XCTAssertTrue(budget.canEscalate(now: t0))
        budget.recordEscalation(now: t0)

        XCTAssertFalse(budget.canEscalate(now: t0.addingTimeInterval(10)), "cooldown must suppress rapid repeat escalation")
        XCTAssertTrue(budget.canEscalate(now: t0.addingTimeInterval(25)))
        budget.recordEscalation(now: t0.addingTimeInterval(25))

        XCTAssertFalse(budget.canEscalate(now: t0.addingTimeInterval(60)), "window budget exhausted after 2 escalations")
        XCTAssertTrue(budget.canEscalate(now: t0.addingTimeInterval(125)), "budget recovers after oldest escalation leaves window")
    }

    @MainActor
    func testSupervisorRejectsZeroReadyReplacementAndExcludesAcceptedFromRetired() {
        let supervisor = TunnelSupervisor()
        let attempt = UUID()
        supervisor.beginAttempt(id: attempt)
        let epoch = supervisor.poolEpoch

        let live = FakeWorkerHandle(port: 44001)
        supervisor.registerLaunchingWorker(handle: live, attemptId: attempt, epoch: epoch, isPrimary: true)
        XCTAssertTrue(supervisor.markWorkerReady(workerId: live.workerId, attemptId: attempt, epoch: epoch))

        let deadCandidate = FakeWorkerHandle(port: 44002, isRunning: false)
        XCTAssertNil(supervisor.installReplacementPool(newHandles: [deadCandidate], attemptId: attempt))
        XCTAssertEqual(supervisor.activePorts, [44001], "zero-ready replacement must preserve existing live pool")

        let freshLive = FakeWorkerHandle(port: 44003)
        let swap = supervisor.installReplacementPool(newHandles: [live, freshLive], attemptId: attempt)
        XCTAssertNotNil(swap)
        XCTAssertEqual(swap?.accepted.map(\.workerId), [live.workerId, freshLive.workerId])
        XCTAssertTrue(swap?.retired.isEmpty == true, "re-accepted handles must not appear in retired set")
    }

    @MainActor
    func testWebsiteDiagnosticTargetsNormalizationAndSupportBundle() throws {
        let hosts = Set(VPNManager.defaultWebsiteTargets.map(\.host))
        for required in ["google.com", "apple.com", "claude.ai", "chatgpt.com", "microsoft.com", "github.com"] {
            XCTAssertTrue(hosts.contains(required), "missing diagnostic target \(required)")
        }

        XCTAssertEqual(VPNManager.normalizeWebsiteHost("  https://Claude.AI/chats "), "claude.ai")
        XCTAssertEqual(VPNManager.normalizeWebsiteHost("x.com:443/home"), "x.com")
        XCTAssertNil(VPNManager.normalizeWebsiteHost("localhost"))
        XCTAssertNil(VPNManager.normalizeWebsiteHost("   "))
        XCTAssertNil(VPNManager.normalizeWebsiteHost("bad host.com"))

        XCTAssertTrue(VPNManager.isWebsiteHttpStatusReachable(200))
        XCTAssertTrue(VPNManager.isWebsiteHttpStatusReachable(301))
        XCTAssertTrue(VPNManager.isWebsiteHttpStatusReachable(403))
        XCTAssertFalse(VPNManager.isWebsiteHttpStatusReachable(502))

        let cf310 = NSError(domain: kCFErrorDomainCFNetwork as String, code: 310, userInfo: nil)
        XCTAssertEqual(
            VPNManager.formatWebsiteDiagnosticError(cf310),
            "SOCKS5/TLS handshake failed or timed out (CFNetwork 310)"
        )
        let timedOut = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorTimedOut,
            userInfo: [NSLocalizedDescriptionKey: "The request timed out."]
        )
        XCTAssertEqual(VPNManager.formatWebsiteDiagnosticError(timedOut), "The request timed out.")

        let checks = [
            WebsiteCheckResult(host: "google.com", label: "Google", status: .reachable, httpStatusCode: 301, latencyMs: 88, detail: "HTTP 301 · 88ms"),
            WebsiteCheckResult(host: "chatgpt.com", label: "ChatGPT", status: .failed, httpStatusCode: nil, latencyMs: 6000, detail: "Timed out")
        ]
        let data = try SupportBundleExporter.exportJSON(
            profileName: "Tokyo",
            endpoint: "ubuntu@1.2.3.4:22",
            mode: "fullVPN",
            utunName: "utun9",
            snapshot: .empty,
            events: [],
            logs: [],
            websiteChecks: checks
        )
        let json = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(json.contains("\"websiteChecks\""))
        XCTAssertTrue(json.contains("\"chatgpt.com\""))
    }

    func testPortPoolDeprioritizesStalledWorkersAndExcludesOnDnsRetry() {
        let t0 = Date()
        let pool = OpenSshPortPool(ports: [5301, 5302])

        // Worker 5302 is busy with 1 healthy flow while 5301 has 0 active flows,
        // yet after 5301 suffers a post-CONNECT stall, nextPort() must steer traffic to 5302.
        let healthyLease = pool.beginFlow(on: 5302)
        defer { healthyLease.end() }
        pool.recordPostConnectStall(on: 5301, now: t0)

        for _ in 0..<5 {
            XCTAssertEqual(pool.nextPort(now: t0), 5302)
        }
        XCTAssertEqual(pool.dnsPort(now: t0), 5302)
        XCTAssertEqual(pool.dnsPort(excluding: 5302, now: t0), 5301)

        // Two more post-CONNECT stalls quarantine 5301 cleanly.
        pool.recordPostConnectStall(on: 5301, now: t0)
        pool.recordPostConnectStall(on: 5301, now: t0)
        XCTAssertTrue(pool.isQuarantined(5301, now: t0))

        // Upstream bytes arriving recover worker 5301.
        pool.recordUpstreamProgress(on: 5301)
        XCTAssertFalse(pool.isQuarantined(5301, now: t0))
        XCTAssertEqual(pool.workerHealth(on: 5301)?.consecutiveStalls, 0)
    }

    func testCloudflareTraceParsingAndBenchmarkSummary() {
        let trace = "fl=123\nh=speed.cloudflare.com\nip=203.0.113.9\nts=1.0\ncolo=NRT\nloc=JP\n"
        let parsed = VPNManager.parseCloudflareTrace(trace)
        XCTAssertEqual(parsed.ip, "203.0.113.9")
        XCTAssertEqual(parsed.colo, "NRT")
        XCTAssertNil(VPNManager.parseCloudflareTrace("garbage").ip)

        let result = ThroughputBenchmarkResult(
            id: UUID(), finishedAt: Date(), path: "Direct (system network)",
            egressIP: "203.0.113.9", colo: "NRT", latencyMs: 42,
            downloadMbps: 87.26, uploadMbps: nil, error: nil
        )
        XCTAssertEqual(
            result.summary,
            "Direct (system network) · egress 203.0.113.9 (NRT) · latency 42 ms · down 87.3 Mbps · up n/a"
        )
    }

    func testLocalAddressFaultsDoNotCountAsServerFailures() {
        // OpenSSH stderr carried into the exit error, and Network.framework's wording.
        XCTAssertTrue(VPNManager.isLocalNetworkFault(
            "OpenSSH exited with status 255: ssh: connect to host 168.138.193.187 port 22: Can't assign requested address"
        ))
        XCTAssertTrue(VPNManager.isLocalNetworkFault(
            "The operation couldn\u{2019}t be completed. (Network.NWError error 49 - Can\u{2019}t assign requested address)"
        ))
        // Genuine server or path problems still count toward failover.
        XCTAssertFalse(VPNManager.isLocalNetworkFault("OpenSSH exited with status 255: ssh: connect to host 1.2.3.4 port 22: Operation timed out"))
        XCTAssertFalse(VPNManager.isLocalNetworkFault("kex_exchange_identification: read: Connection reset by peer"))
        XCTAssertFalse(VPNManager.isLocalNetworkFault("OpenSSH exited with status 255"))
    }

    func testLogRateLimiterRefillsEachMinuteAndReportsDrops() {
        var limiter = LogRateLimiter(limit: 2, windowSeconds: 60)
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(limiter.admit(now: t0).log)
        XCTAssertTrue(limiter.admit(now: t0.addingTimeInterval(1)).log)
        XCTAssertFalse(limiter.admit(now: t0.addingTimeInterval(2)).log)
        XCTAssertFalse(limiter.admit(now: t0.addingTimeInterval(3)).log)
        // Hours into a session, failures are logged again, with a note of what was dropped.
        let later = limiter.admit(now: t0.addingTimeInterval(3_600))
        XCTAssertTrue(later.log)
        XCTAssertEqual(later.suppressedEarlier, 2)
        // The note is given once.
        XCTAssertEqual(limiter.admit(now: t0.addingTimeInterval(3_601)).suppressedEarlier, 0)
    }

    func testUnreachableNetworkAfterWakeDoesNotCountTowardFailover() {
        // Seen in the Mac soak: two attempts in the 4 s after a wake failed this way and,
        // counted as server failures, moved the session to a slower backup VPS.
        XCTAssertEqual(
            VPNManager.localNetworkFault("OpenSSH exited with status 255: ssh: connect to host 138.2.31.190 port 22: Network is unreachable"),
            .networkUnreachable
        )
        XCTAssertEqual(
            VPNManager.localNetworkFault("The operation couldn\u{2019}t be completed. (Network.NWError error 50 - Network is down)"),
            .networkUnreachable
        )
        XCTAssertEqual(
            VPNManager.localNetworkFault("ssh: connect to host 1.2.3.4 port 22: Can't assign requested address"),
            .addressNotAvailable
        )
        // An unreachable host can be the server's side, so it still counts.
        XCTAssertNil(VPNManager.localNetworkFault("ssh: connect to host 1.2.3.4 port 22: No route to host"))
    }

    func testFailuresWhileTheNetworkIsDownOrSettlingDoNotCountTowardFailover() {
        // Seen overnight in the third Mac round: during dark wakes ssh exited with status 255
        // and no message while the path had no uplink or had changed seconds earlier, and the
        // session failed over twice to slower backup servers.
        let start = Date(timeIntervalSince1970: 1_000_000)
        let wifi = NetworkPathSnapshot(isUp: true, interfaces: ["en0"])

        XCTAssertEqual(
            VPNManager.localNetworkState(
                path: NetworkPathSnapshot(isUp: true, interfaces: []),
                lastPathChangeAt: nil,
                attemptStartedAt: start
            ),
            .noUplink,
            "\"up:\" with no physical interface is no network at all"
        )
        XCTAssertEqual(
            VPNManager.localNetworkState(path: NetworkPathSnapshot(isUp: false, interfaces: ["en0"]), lastPathChangeAt: nil, attemptStartedAt: start),
            .noUplink
        )
        XCTAssertEqual(
            VPNManager.localNetworkState(path: wifi, lastPathChangeAt: start.addingTimeInterval(-12), attemptStartedAt: start),
            .networkChanging,
            "the path came up 12 s before the attempt"
        )
        XCTAssertEqual(
            VPNManager.localNetworkState(path: wifi, lastPathChangeAt: start.addingTimeInterval(1), attemptStartedAt: start),
            .networkChanging,
            "the path changed during the attempt"
        )
        XCTAssertNil(
            VPNManager.localNetworkState(path: wifi, lastPathChangeAt: start.addingTimeInterval(-60), attemptStartedAt: start),
            "a settled network leaves the failure to the server"
        )
        XCTAssertNil(VPNManager.localNetworkState(path: nil, lastPathChangeAt: nil, attemptStartedAt: start))
    }

    func testOnlyReturningFromNoUplinkAsksForAFreshGatewayPin() {
        func path(_ interfaces: Set<String>, up: Bool = true) -> NetworkPathSnapshot {
            NetworkPathSnapshot(isUp: up, interfaces: interfaces, isExpensive: false, isConstrained: false, routeFingerprint: nil)
        }
        // With the VPN up the path stays "satisfied" through the utun, so no uplink reads as "up:".
        XCTAssertTrue(NetworkPathSnapshot.returnedFromNoUplink(from: path([]), to: path(["en0"])))
        XCTAssertTrue(NetworkPathSnapshot.returnedFromNoUplink(from: path([], up: false), to: path(["en0"])))
        XCTAssertFalse(NetworkPathSnapshot.returnedFromNoUplink(from: path(["en0"]), to: path([])))
        XCTAssertFalse(NetworkPathSnapshot.returnedFromNoUplink(from: path(["en0"]), to: path(["en0", "en12"])),
                       "a USB iPhone beside a working Wi-Fi keeps the pin")
    }

    func testUnreachableNetworkAndMissingSourceAddressAskForARouteRebuild() {
        // Round 10: plugging an iPhone in by USB left every ssh to the VPS failing with
        // "Network is unreachable" while the path looked unchanged; only rebuilding the VPS
        // route (a manual reconnect) cleared it.
        let unreachable = VPNManager.localNetworkFault(
            "OpenSSH exited with status 255: ssh: connect to host 158.247.219.151 port 22: Network is unreachable"
        )
        XCTAssertEqual(unreachable, .networkUnreachable)
        XCTAssertEqual(unreachable?.asksForRouteRebuild, true)
        XCTAssertTrue(LocalNetworkFault.addressNotAvailable.asksForRouteRebuild)
        // Without an uplink, or while it is changing, the helper rebuilds on its own.
        XCTAssertFalse(LocalNetworkFault.noUplink.asksForRouteRebuild)
        XCTAssertFalse(LocalNetworkFault.networkChanging.asksForRouteRebuild)
    }

    func testRouteRefreshRequestsAreSpacedOut() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(VPNManager.routeRefreshDue(lastRequestAt: nil, now: t0))
        XCTAssertFalse(VPNManager.routeRefreshDue(lastRequestAt: t0, now: t0.addingTimeInterval(3)))
        XCTAssertTrue(VPNManager.routeRefreshDue(
            lastRequestAt: t0,
            now: t0.addingTimeInterval(VPNManager.routeRefreshMinInterval)
        ))
    }

    func testFreshWorkersAreRetriedWhileTheLocalNetworkSettles() {
        // Round 6: after a switch, fresh workers failed with EADDRNOTAVAIL and nothing retried
        // them until the liveness probes escalated, about 20 s per switch.
        let delays = (0..<5).map { VPNManager.freshWorkerRetryDelay(fault: .addressNotAvailable, retry: $0) }
        XCTAssertEqual(delays, [2, 3, 4, nil, nil])
        XCTAssertEqual(VPNManager.freshWorkerRetryDelay(fault: .networkChanging, retry: 0), 2)
        XCTAssertEqual(VPNManager.freshWorkerRetryDelay(fault: .networkUnreachable, retry: 1), 3)
        XCTAssertNil(VPNManager.freshWorkerRetryDelay(fault: nil, retry: 0),
                     "a server-side failure keeps the existing workers and waits for the probes")
        XCTAssertNil(VPNManager.freshWorkerRetryDelay(fault: .addressNotAvailable, retry: -1))

        // The retries finish within the window in which the liveness probes would escalate.
        XCTAssertLessThanOrEqual(VPNManager.freshWorkerRetryDelays.reduce(0, +), 10)
        // A route rebuild can be asked for again by the second retry (2 s + 3 s after the first).
        XCTAssertLessThanOrEqual(
            VPNManager.routeRefreshMinInterval,
            VPNManager.freshWorkerRetryDelays[0] + VPNManager.freshWorkerRetryDelays[1]
        )
    }

    func testExistingWorkersAreTestedAsSoonAsFreshWorkersTimeOut() {
        // Round 21b: after a switch to a network that could not reach the VPS, fresh workers
        // timed out three times and the dead existing workers were kept for 38 s.
        XCTAssertTrue(VPNManager.shouldProbeExistingWorkers(
            afterFreshFailure: "OpenSSH exited with status 255: ssh: connect to host 168.138.193.187 port 22: Operation timed out"))
        XCTAssertTrue(VPNManager.shouldProbeExistingWorkers(afterFreshFailure: "Connection timeout during banner exchange"))
        // Instant local faults while the network settles say nothing yet about the VPS.
        XCTAssertFalse(VPNManager.shouldProbeExistingWorkers(
            afterFreshFailure: "ssh: connect to host 168.138.193.187 port 22: Can't assign requested address"))
        XCTAssertFalse(VPNManager.shouldProbeExistingWorkers(
            afterFreshFailure: "ssh: connect to host 168.138.193.187 port 22: Network is unreachable"))
        // Neither do other server answers.
        XCTAssertFalse(VPNManager.shouldProbeExistingWorkers(afterFreshFailure: "Permission denied (publickey)"))
        XCTAssertFalse(VPNManager.shouldProbeExistingWorkers(afterFreshFailure: "Connection refused"))
        // One probe fits before the first retry is due, so testing first delays little.
        XCTAssertLessThanOrEqual(VPNManager.poolProbeTimeoutSeconds, VPNManager.freshWorkerRetryDelays.reduce(0, +))
    }

    func testOnlyOneTimeoutIsExcusedPerNetworkChange() {
        // Round 23: path changes at 20:08:45 and 20:08:50 (one switch), then reconnect timeouts
        // ending 20:08:52, 20:09:02 and 20:09:13, each within 15 s of a change. All three were
        // excused, and failover came after three more.
        let t = { (s: Double) in Date(timeIntervalSince1970: 1_000_000 + s) }
        let firstChange = t(45), lastChange = t(50)
        // The first timeout after the switch is excused.
        XCTAssertTrue(VPNManager.excusesFailedReconnect(
            fault: .networkChanging, timedOut: true, pathChangeAt: firstChange, lastExcusedTimeoutAt: nil))
        // The next, with only the same switch's later path event before it, counts.
        XCTAssertFalse(VPNManager.excusesFailedReconnect(
            fault: .networkChanging, timedOut: true, pathChangeAt: lastChange, lastExcusedTimeoutAt: t(52)))
        // Another network change after the excused timeout excuses one more.
        XCTAssertTrue(VPNManager.excusesFailedReconnect(
            fault: .networkChanging, timedOut: true, pathChangeAt: t(60), lastExcusedTimeoutAt: t(52)))
        // Round 23b: a fresh worker timed out at 20:48:16, after the switch's last path event
        // at 20:48:10; that timeout was the excused one, so the reconnect's first one counts.
        XCTAssertFalse(VPNManager.excusesFailedReconnect(
            fault: .networkChanging, timedOut: true, pathChangeAt: t(70), lastExcusedTimeoutAt: t(76)))
        // Instant local faults and failures with no uplink are always excused.
        XCTAssertTrue(VPNManager.excusesFailedReconnect(
            fault: .addressNotAvailable, timedOut: false, pathChangeAt: lastChange, lastExcusedTimeoutAt: t(52)))
        XCTAssertTrue(VPNManager.excusesFailedReconnect(
            fault: .noUplink, timedOut: true, pathChangeAt: lastChange, lastExcusedTimeoutAt: t(52)))
        // A quick failure while the network changes is excused as before.
        XCTAssertTrue(VPNManager.excusesFailedReconnect(
            fault: .networkChanging, timedOut: false, pathChangeAt: lastChange, lastExcusedTimeoutAt: t(52)))

        XCTAssertTrue(VPNManager.isTimeoutFailure("ssh: connect to host 168.138.193.187 port 22: Operation timed out"))
        XCTAssertFalse(VPNManager.isTimeoutFailure("ssh: connect to host 168.138.193.187 port 22: Can't assign requested address"))
    }

    func testReconnectRetriesQuicklyWhileTheLocalNetworkSettles() {
        // Round 7: a switch that dropped the interface killed every worker; the reconnect loop
        // backed off 1, 2, 4, 8 s through instant EADDRNOTAVAIL failures and the tunnel came
        // back 20-28 s after the switch.
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let waits = (0..<6).map {
            VPNManager.reconnectWaitSeconds(attempt: $0, localFaultsSince: t0, now: t0.addingTimeInterval(Double($0) * 2))
        }
        XCTAssertEqual(waits, [1, 2, 2, 2, 2, 2])

        // Server-side failures keep the ladder.
        XCTAssertEqual(VPNManager.reconnectWaitSeconds(attempt: 3, localFaultsSince: nil, now: t0), 8)
        // A Mac that stays offline goes back to the ladder after the window.
        XCTAssertEqual(
            VPNManager.reconnectWaitSeconds(
                attempt: 6,
                localFaultsSince: t0,
                now: t0.addingTimeInterval(VPNManager.localFaultFastRetryWindow)
            ),
            VPNManager.reconnectDelaySeconds(attempt: 6)
        )
        // A short profile ceiling still wins.
        XCTAssertEqual(VPNManager.reconnectWaitSeconds(attempt: 0, maxDelaySeconds: 4, localFaultsSince: t0, now: t0), 1)

        // The fast cadence covers the helper's route follow-up (about 1 s after it sees the
        // change) with several attempts to spare.
        XCTAssertGreaterThanOrEqual(
            VPNManager.localFaultFastRetryWindow / Double(VPNManager.localFaultRetrySeconds),
            5
        )
    }

    func testHelperRepairBudgetAllowsBackToBackFaultsButStopsALoop() {
        // Mac validation: a hev kill and a helper restart 8 s apart must both be repaired.
        var budget = VPNManager.makeHelperRepairBudget()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(budget.canEscalate(now: t0))
        budget.recordEscalation(now: t0)
        XCTAssertTrue(budget.canEscalate(now: t0.addingTimeInterval(8)))
        budget.recordEscalation(now: t0.addingTimeInterval(8))
        XCTAssertTrue(budget.canEscalate(now: t0.addingTimeInterval(20)))
        budget.recordEscalation(now: t0.addingTimeInterval(20))
        // A fourth failure inside ten minutes is a crash loop: disconnect instead.
        XCTAssertFalse(budget.canEscalate(now: t0.addingTimeInterval(60)))
        // Later in a long session, repairs are available again.
        XCTAssertTrue(budget.canEscalate(now: t0.addingTimeInterval(700)))
    }

    func testPoolProbeCurrencyRequiresSameAttemptEpochAndMaintainableState() {
        let attempt = UUID()
        XCTAssertTrue(VPNManager.isPoolProbeCurrent(capturedAttemptId: attempt, capturedEpoch: 4, currentAttemptId: attempt, currentEpoch: 4, canMaintain: true))
        XCTAssertFalse(VPNManager.isPoolProbeCurrent(capturedAttemptId: attempt, capturedEpoch: 4, currentAttemptId: attempt, currentEpoch: 5, canMaintain: true),
                       "a pool replaced during the probe must not be escalated by the old result")
        XCTAssertFalse(VPNManager.isPoolProbeCurrent(capturedAttemptId: attempt, capturedEpoch: 4, currentAttemptId: UUID(), currentEpoch: 4, canMaintain: true),
                       "a disconnect or new attempt during the probe invalidates it")
        XCTAssertFalse(VPNManager.isPoolProbeCurrent(capturedAttemptId: attempt, capturedEpoch: 4, currentAttemptId: attempt, currentEpoch: 4, canMaintain: false))
    }

    func testStaleGenerationResultsDoNotTouchAReusedPort() {
        let t0 = Date()
        let pool = OpenSshPortPool(ports: [5701])
        let oldGeneration = pool.generation(of: 5701)
        XCTAssertNotNil(oldGeneration)

        // The worker on 5701 is replaced by a new worker that happens to reuse the port.
        pool.replaceAll(ports: [5701])
        let newGeneration = pool.generation(of: 5701)
        XCTAssertNotEqual(oldGeneration, newGeneration)

        // Late results from the old worker are ignored...
        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            pool.recordDialFailure(on: 5701, kind: .localWorkerFailure, now: t0, generation: oldGeneration)
        }
        XCTAssertFalse(pool.isQuarantined(5701, now: t0))
        XCTAssertEqual(pool.workerHealth(on: 5701)?.failures, 0)

        // ...while results for the current worker still count.
        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            pool.recordDialFailure(on: 5701, kind: .localWorkerFailure, now: t0, generation: newGeneration)
        }
        XCTAssertTrue(pool.isQuarantined(5701, now: t0))
        pool.recordDialSuccess(on: 5701, generation: oldGeneration)
        XCTAssertTrue(pool.isQuarantined(5701, now: t0), "an old success must not clear the current worker either")
        pool.recordDialSuccess(on: 5701, generation: newGeneration)
        XCTAssertFalse(pool.isQuarantined(5701, now: t0))

        XCTAssertNil(pool.generation(of: 9999))
    }

    func testRetiredWorkersDrainByTheirOwnLeases() {
        let pool = OpenSshPortPool(ports: [5801, 5802])
        let oldA = pool.beginFlow(on: 5801)
        let oldB = pool.beginFlow(on: 5801)

        // Refresh: fresh workers take over; 5801/5802 retire.
        pool.replaceAll(ports: [5811, 5812])
        XCTAssertEqual(pool.allPorts, [5811, 5812])
        XCTAssertEqual(pool.activeFlowCount(onPorts: [5801, 5802]), 2, "retiring worker keeps its in-flight count")
        XCTAssertNil(pool.generation(of: 5801), "a retired port is out of rotation")

        // New traffic on fresh workers does not hold the retired workers open.
        let fresh = pool.beginFlow(on: 5811)
        oldA.end()
        XCTAssertEqual(pool.activeFlowCount(onPorts: [5801, 5802]), 1)
        oldB.end()
        XCTAssertEqual(pool.activeFlowCount(onPorts: [5801, 5802]), 0)
        XCTAssertEqual(pool.activeFlowCount(on: 5811), 1)
        fresh.end()

        // A later worker reusing a drained port starts clean.
        pool.add(port: 5801)
        XCTAssertEqual(pool.activeFlowCount(on: 5801), 0)
    }

    // MARK: - Worker identity and drain policy (plan N7, Sprint 10)

    /// A late result for a worker that was replaced must not land on the new worker that reuses
    /// its port.
    func testResultsForAnOldGenerationDoNotTouchAWorkerReusingItsPort() throws {
        let pool = OpenSshPortPool(ports: [6001])
        let old = try XCTUnwrap(pool.nextWorker())
        pool.replaceAll(ports: [6001])
        let fresh = try XCTUnwrap(pool.nextWorker())
        XCTAssertEqual(old.port, fresh.port)
        XCTAssertNotEqual(old.generation, fresh.generation)

        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            pool.recordPostConnectStall(on: old.port, generation: old.generation)
            pool.recordDialFailure(on: old.port, kind: .localWorkerFailure, generation: old.generation)
        }
        XCTAssertFalse(pool.recordDnsStall(on: old.port, generation: old.generation))
        XCTAssertFalse(pool.isQuarantined(fresh.port), "the old worker's stalls must not quarantine the new one")
        XCTAssertEqual(pool.workerHealth(on: fresh.port)?.failures, 0)

        pool.recordPostConnectStall(on: fresh.port, generation: fresh.generation)
        XCTAssertEqual(pool.workerHealth(on: fresh.port)?.consecutiveStalls, 1)
        pool.recordUpstreamProgress(on: old.port, generation: old.generation)
        XCTAssertEqual(pool.workerHealth(on: fresh.port)?.consecutiveStalls, 1, "old progress must not clear it either")
        pool.recordUpstreamProgress(on: fresh.port, generation: fresh.generation)
        XCTAssertEqual(pool.workerHealth(on: fresh.port)?.consecutiveStalls, 0)

        let staleLease = pool.beginFlow(on: old)
        XCTAssertEqual(pool.activeFlowCount(on: fresh.port), 0, "a lease for an old generation counts nothing")
        XCTAssertNil(staleLease.worker)
    }

    /// Leases are taken when a dial starts, so a burst of new flows spreads over the workers
    /// instead of all picking the one that looked idle.
    func testDialsInProgressCountAsLoad() throws {
        let pool = OpenSshPortPool(ports: [6101, 6102, 6103])
        var leases: [PoolFlowLease] = []
        var perPort: [UInt16: Int] = [:]
        for _ in 0..<9 {
            let worker = try XCTUnwrap(pool.nextWorker())
            leases.append(pool.beginFlow(on: worker))
            perPort[worker.port, default: 0] += 1
        }
        XCTAssertEqual(perPort, [6101: 3, 6102: 3, 6103: 3])
        leases.forEach { $0.end() }
        XCTAssertEqual(pool.activeFlowCount(onPorts: [6101, 6102, 6103]), 0)
    }

    func testAPoolThatStillReceivesDataIsSlowNotDead() throws {
        XCTAssertEqual(VPNManager.poolLivenessVerdict(probeSucceeded: true, receivedRecently: false), .alive)
        XCTAssertEqual(VPNManager.poolLivenessVerdict(probeSucceeded: false, receivedRecently: true), .slow,
                       "probes that time out on a lossy line do not end a pool whose flows still receive data")
        XCTAssertEqual(VPNManager.poolLivenessVerdict(probeSucceeded: false, receivedRecently: false), .dead)
        XCTAssertGreaterThan(VPNManager.poolProbeTimeoutSeconds, 3, "longer than one SYN resend after a loss")

        // What the verdict reads: data on any registered worker within the window.
        let pool = OpenSshPortPool(ports: [6251, 6252])
        let worker = try XCTUnwrap(pool.nextWorker())
        let lease = pool.beginFlow(on: worker)
        let t0: UInt64 = 1_000_000_000_000
        let window = VPNManager.poolProbeActivityWindowSeconds
        XCTAssertFalse(pool.hasRecentActivity(onPorts: pool.allPorts, withinSeconds: window, nowNs: t0))
        lease.noteUpstreamBytes(nowNs: t0)
        XCTAssertTrue(pool.hasRecentActivity(onPorts: pool.allPorts, withinSeconds: window, nowNs: t0 + 4_000_000_000))
        XCTAssertFalse(pool.hasRecentActivity(onPorts: pool.allPorts, withinSeconds: window, nowNs: t0 + 6_000_000_000),
                       "a pool that has received nothing for longer than the window is dead")
        lease.end()
    }

    func testRetiredWorkerActivityIsTrackedWhileItDrains() throws {
        let pool = OpenSshPortPool(ports: [6201])
        let worker = try XCTUnwrap(pool.nextWorker())
        let lease = pool.beginFlow(on: worker)
        let t0: UInt64 = 1_000_000_000_000
        lease.noteUpstreamBytes(nowNs: t0)
        XCTAssertTrue(pool.hasRecentActivity(onPorts: [6201], withinSeconds: 1, nowNs: t0 + 500_000_000))

        // Retired, still carrying its flow: activity keeps counting.
        pool.replaceAll(ports: [6211])
        lease.noteUpstreamBytes(nowNs: t0 + 2_000_000_000)
        XCTAssertTrue(pool.hasRecentActivity(onPorts: [6201], withinSeconds: 1, nowNs: t0 + 2_500_000_000))
        XCTAssertFalse(pool.hasRecentActivity(onPorts: [6201], withinSeconds: 1, nowNs: t0 + 4_000_000_000),
                       "a path that stopped delivering is no longer active")

        // Notices are throttled to one per half second per flow.
        lease.noteUpstreamBytes(nowNs: t0 + 2_100_000_000)
        XCTAssertFalse(pool.hasRecentActivity(onPorts: [6201], withinSeconds: 0.2, nowNs: t0 + 2_250_000_000))

        lease.end()
        XCTAssertFalse(pool.hasRecentActivity(onPorts: [6201], withinSeconds: 60, nowNs: t0 + 2_300_000_000),
                       "a drained port is forgotten")
    }

    @MainActor
    func testRetiredWorkerWithLiveTrafficDrainsUntilItsFlowsEnd() {
        let supervisor = TunnelSupervisor()
        let w = FakeWorkerHandle(port: 6301)
        let flows = LockedCounter(1)
        let done = expectation(description: "drained")
        let started = Date()
        var remaining: Int?
        supervisor.retireWorkers(
            [w],
            activeFlowCount: { flows.value },
            graceSeconds: 0.2,
            maxDrainSeconds: 5,
            stillCarryingTraffic: { true }
        ) { left in
            remaining = left
            done.fulfill()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { flows.set(0) }
        wait(for: [done], timeout: 5)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(elapsed, 0.7, "kept past the grace while its flow still received data")
        XCTAssertLessThan(elapsed, 3)
        XCTAssertEqual(remaining, 0, "the flow finished on its own")
        XCTAssertEqual(w.stopCallCount, 1)
    }

    @MainActor
    func testRetiredWorkerOnADeadPathClosesAtTheGrace() {
        let supervisor = TunnelSupervisor()
        let w = FakeWorkerHandle(port: 6401)
        let done = expectation(description: "closed")
        let started = Date()
        var remaining: Int?
        supervisor.retireWorkers(
            [w],
            activeFlowCount: { 2 },
            graceSeconds: 0.2,
            maxDrainSeconds: 5,
            stillCarryingTraffic: { false }
        ) { left in
            remaining = left
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
        XCTAssertEqual(remaining, 2)
    }

    @MainActor
    func testRetiredWorkerDrainIsBounded() {
        let supervisor = TunnelSupervisor()
        let w = FakeWorkerHandle(port: 6501)
        let done = expectation(description: "closed")
        let started = Date()
        supervisor.retireWorkers(
            [w],
            activeFlowCount: { 1 },
            graceSeconds: 0.1,
            maxDrainSeconds: 0.6,
            stillCarryingTraffic: { true }
        ) { _ in done.fulfill() }
        wait(for: [done], timeout: 5)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(elapsed, 0.5)
        XCTAssertLessThan(elapsed, 2)
        XCTAssertGreaterThan(VPNManager.retiredWorkerMaxDrainSeconds, 1)
        XCTAssertLessThanOrEqual(VPNManager.retiredWorkerMaxDrainSeconds, 30)
    }

    @MainActor
    func testSupervisorAndPoolStayInStepAcrossReplacement() {
        let supervisor = TunnelSupervisor()
        let attempt = UUID()
        supervisor.beginAttempt(id: attempt)
        let pool = OpenSshPortPool(ports: [])

        let first = [FakeWorkerHandle(port: 5901), FakeWorkerHandle(port: 5902)]
        let swap1 = supervisor.installReplacementPool(newHandles: first, attemptId: attempt)
        pool.replaceAll(ports: swap1?.accepted.map(\.socksPort) ?? [])
        XCTAssertEqual(Set(supervisor.activePorts), Set(pool.allPorts))

        // An all-dead replacement is rejected and leaves both views untouched.
        let dead = [FakeWorkerHandle(port: 5911, isRunning: false)]
        XCTAssertNil(supervisor.installReplacementPool(newHandles: dead, attemptId: attempt))
        XCTAssertEqual(Set(supervisor.activePorts), [5901, 5902])
        XCTAssertEqual(Set(pool.allPorts), [5901, 5902])

        // A replacement that reuses port 5901 for a new worker.
        let reused = FakeWorkerHandle(port: 5901)
        let oldEpoch = supervisor.poolEpoch
        let swap2 = supervisor.installReplacementPool(newHandles: [reused], attemptId: attempt)
        pool.replaceAll(ports: swap2?.accepted.map(\.socksPort) ?? [])
        XCTAssertEqual(Set(supervisor.activePorts), Set(pool.allPorts))

        // The old 5901 worker's late exit cannot remove the new worker's port.
        XCTAssertNil(supervisor.handleWorkerExit(workerId: first[0].workerId, attemptId: attempt, epoch: oldEpoch, port: 5901, code: 1))
        XCTAssertNil(supervisor.handleWorkerExit(workerId: first[0].workerId, attemptId: attempt, epoch: supervisor.poolEpoch, port: 5901, code: 1))
        XCTAssertEqual(supervisor.activePorts, [5901])
        XCTAssertEqual(pool.allPorts, [5901])
    }

    func testRemoteRejectionClearsStaleFailureHistory() {
        let t0 = Date()
        let pool = OpenSshPortPool(ports: [5401, 5402])

        // Push 5401 into quarantine through post-CONNECT stalls plus a local failure.
        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            pool.recordPostConnectStall(on: 5401, now: t0)
        }
        pool.recordDialFailure(on: 5401, now: t0)
        XCTAssertTrue(pool.isQuarantined(5401, now: t0))

        // A remote rejection proves the worker relayed a request end to end.
        let kind = pool.recordDialFailure(
            on: 5401,
            error: Socks5DialError.remoteRejected(replyCode: 5, message: "refused"),
            now: t0
        )
        XCTAssertEqual(kind, .remoteRejection)
        XCTAssertFalse(pool.isQuarantined(5401, now: t0))
        let health = pool.workerHealth(on: 5401)
        XCTAssertEqual(health?.consecutiveFailures, 0)
        XCTAssertEqual(health?.consecutiveStalls, 0)
        XCTAssertEqual(health?.consecutiveTimeouts, 0)
        XCTAssertNil(health?.lastFailureAt)
        XCTAssertEqual(health?.remoteRejections, 1)
        XCTAssertEqual(health?.failures, 4, "cumulative failure counter is history and is kept")

        // With no residual penalty, the idle recovered worker wins over a busy one.
        let busy = pool.beginFlow(on: 5402)
        defer { busy.end() }
        XCTAssertEqual(pool.nextPort(now: t0), 5401)
    }

    func testDnsStallsAloneDoNotQuarantineOrSuspectWorkers() {
        let t0 = Date()
        let pool = OpenSshPortPool(ports: [5501, 5502])

        // A slow resolver: many DNS stalls on every worker, nothing else wrong.
        for _ in 0..<10 {
            XCTAssertFalse(pool.recordDnsStall(on: 5501, now: t0))
            XCTAssertFalse(pool.recordDnsStall(on: 5502, now: t0))
        }
        XCTAssertFalse(pool.isQuarantined(5501, now: t0))
        XCTAssertFalse(pool.areAllWorkersQuarantined(now: t0))
        XCTAssertFalse(pool.areAllWorkersSuspectingBlackhole(now: t0))
        XCTAssertEqual(pool.workerHealth(on: 5501)?.dnsStalls, 10)
        XCTAssertEqual(pool.workerHealth(on: 5501)?.consecutiveStalls, 0)
        XCTAssertEqual(pool.workerHealth(on: 5501)?.failures, 0)
    }

    func testDnsStallCountsWhenCorroboratedByTcpStallOrTimeout() {
        let t0 = Date()
        let pool = OpenSshPortPool(ports: [5601, 5602])

        // An independent TCP flow stall on the same worker makes the DNS stall count.
        pool.recordPostConnectStall(on: 5601, now: t0)
        XCTAssertTrue(pool.recordDnsStall(on: 5601, now: t0))
        XCTAssertTrue(pool.recordDnsStall(on: 5601, now: t0))
        XCTAssertTrue(pool.isQuarantined(5601, now: t0))

        // So does a prior dial timeout.
        pool.recordDialFailure(on: 5602, kind: .timeout, now: t0)
        XCTAssertTrue(pool.recordDnsStall(on: 5602, now: t0))
        XCTAssertEqual(pool.workerHealth(on: 5602)?.consecutiveStalls, 1)

        // Upstream progress clears the corroborating signal again.
        pool.recordUpstreamProgress(on: 5602)
        XCTAssertFalse(pool.recordDnsStall(on: 5602, now: t0))
        XCTAssertEqual(pool.workerHealth(on: 5602)?.consecutiveStalls, 0)
    }

    @MainActor
    func testRunBoundedDiagnosticProbesCapsConcurrencyAndStopsWhenCancelled() async {
        final class Tracker: @unchecked Sendable {
            private let lock = NSLock()
            private var inFlight = 0
            private(set) var maxObserved = 0
            private(set) var completed: [Int] = []

            func enter() {
                lock.lock()
                inFlight += 1
                maxObserved = max(maxObserved, inFlight)
                lock.unlock()
            }

            func exit(value: Int) {
                lock.lock()
                inFlight -= 1
                completed.append(value)
                lock.unlock()
            }
        }

        let fullTracker = Tracker()
        var received: [Int] = []
        await VPNManager.runBoundedDiagnosticProbes(
            targets: Array(1...10),
            maxConcurrency: VPNManager.maxWebsiteDiagnosticConcurrency,
            probe: { item in
                fullTracker.enter()
                try? await Task.sleep(nanoseconds: 20_000_000)
                fullTracker.exit(value: item)
                return item
            },
            onResult: { item in
                received.append(item)
                return true
            }
        )
        XCTAssertEqual(VPNManager.maxWebsiteDiagnosticConcurrency, 3)
        XCTAssertLessThanOrEqual(fullTracker.maxObserved, 3)
        XCTAssertEqual(Set(received), Set(1...10))

        // When onResult returns false early, remaining queued targets must not be launched.
        let abortTracker = Tracker()
        var abortedCount = 0
        await VPNManager.runBoundedDiagnosticProbes(
            targets: Array(1...10),
            maxConcurrency: 3,
            probe: { item in
                abortTracker.enter()
                try? await Task.sleep(nanoseconds: 25_000_000)
                abortTracker.exit(value: item)
                return item
            },
            onResult: { _ in
                abortedCount += 1
                return abortedCount < 2
            }
        )
        XCTAssertLessThan(abortTracker.completed.count, 10)
    }

    func testUpdatedThroughputSamplesSkipsIdleZeroChurn() {
        var samples: [ThroughputSample] = []
        samples = VPNManager.updatedThroughputSamples(samples, txBytesPerSec: 0, rxBytesPerSec: 0) ?? samples
        XCTAssertEqual(samples.count, 1)
        samples = VPNManager.updatedThroughputSamples(samples, txBytesPerSec: 0, rxBytesPerSec: 0) ?? samples
        XCTAssertEqual(samples.count, 2)

        // Once flat at zero (>=2 zero samples), further idle ticks must return nil to skip SwiftUI redraws.
        XCTAssertNil(VPNManager.updatedThroughputSamples(samples, txBytesPerSec: 0, rxBytesPerSec: 0))

        // Active traffic appends and respects maxSamples, and zeroes keep shifting until flat again.
        samples = VPNManager.updatedThroughputSamples(samples, txBytesPerSec: 1024, rxBytesPerSec: 2048, maxSamples: 3) ?? samples
        XCTAssertEqual(samples.count, 3)
        XCTAssertNotNil(VPNManager.updatedThroughputSamples(samples, txBytesPerSec: 0, rxBytesPerSec: 0, maxSamples: 3))
        samples = VPNManager.updatedThroughputSamples(samples, txBytesPerSec: 0, rxBytesPerSec: 0, maxSamples: 3) ?? samples
        samples = VPNManager.updatedThroughputSamples(samples, txBytesPerSec: 0, rxBytesPerSec: 0, maxSamples: 3) ?? samples
        samples = VPNManager.updatedThroughputSamples(samples, txBytesPerSec: 0, rxBytesPerSec: 0, maxSamples: 3) ?? samples
        XCTAssertNil(VPNManager.updatedThroughputSamples(samples, txBytesPerSec: 0, rxBytesPerSec: 0, maxSamples: 3))
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Int
    init(_ value: Int) { current = value }
    var value: Int { lock.withLock { current } }
    func set(_ value: Int) { lock.withLock { current = value } }
}
