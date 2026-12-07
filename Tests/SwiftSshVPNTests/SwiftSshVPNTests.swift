import XCTest
import Darwin
@testable import SwiftSshVPN

final class SwiftSshVPNTests: XCTestCase {
    private func makeDnsQuery(txid: UInt16 = 0x1234, name: String, qtype: UInt16 = 1) -> Data {
        var packet = Data([
            UInt8(txid >> 8), UInt8(txid & 0xff),
            0x01, 0x00, // RD
            0x00, 0x01, // QDCOUNT=1
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        ])
        for label in name.split(separator: ".") {
            let bytes = Array(label.utf8)
            packet.append(UInt8(bytes.count))
            packet.append(contentsOf: bytes)
        }
        packet.append(0x00)
        packet.append(contentsOf: [UInt8(qtype >> 8), UInt8(qtype & 0xff), 0x00, 0x01])
        return packet
    }

    private func makeDnsResponse(for query: Data, ttl: UInt32, includeOpt: Bool = false) -> Data {
        var resp = query
        resp[2] = 0x81
        resp[3] = 0x80
        resp[6] = 0x00
        resp[7] = 0x01 // ANCOUNT=1
        resp[10] = 0x00
        resp[11] = includeOpt ? 0x01 : 0x00

        // Compressed pointer to question name (0xc00c), TYPE A (1), CLASS IN (1), TTL, RDLEN=4, 1.2.3.4
        resp.append(contentsOf: [
            0xc0, 0x0c,
            0x00, 0x01,
            0x00, 0x01,
            UInt8((ttl >> 24) & 0xff), UInt8((ttl >> 16) & 0xff), UInt8((ttl >> 8) & 0xff), UInt8(ttl & 0xff),
            0x00, 0x04,
            1, 2, 3, 4
        ])

        if includeOpt {
            // EDNS0 OPT RR (root=0x00, TYPE=41, UDP payload=1232, extRCODE/DO flags=0x00008000, RDLEN=0)
            resp.append(contentsOf: [
                0x00,
                0x00, 41,
                0x04, 0xd0,
                0x00, 0x00, 0x80, 0x00,
                0x00, 0x00
            ])
        }
        return resp
    }

    private func extractFirstAnswerTTL(from resp: Data) -> UInt32 {
        // Question is immediately followed by answer RR starting with 0xc00c (2B) + type(2B) + class(2B) + TTL(4B)
        let qdEnd = resp.count - (resp.count >= 27 ? 27 : 16)
        _ = qdEnd
        // Find 0xc0 0x0c answer marker
        for i in 12..<(resp.count - 10) where resp[i] == 0xc0 && resp[i + 1] == 0x0c {
            return (UInt32(resp[i + 6]) << 24)
                | (UInt32(resp[i + 7]) << 16)
                | (UInt32(resp[i + 8]) << 8)
                | UInt32(resp[i + 9])
        }
        return 0
    }

    func testDnsCacheCaseInsensitiveKeyAndTTLDecrement() {
        let cache = DnsResponseCache()
        let q1 = makeDnsQuery(txid: 0x1111, name: "Api.Example.COM")
        let q2 = makeDnsQuery(txid: 0x2222, name: "api.example.com")
        XCTAssertEqual(DnsResponseCache.questionKey(from: q1), DnsResponseCache.questionKey(from: q2))

        let resp = makeDnsResponse(for: q1, ttl: 120, includeOpt: true)
        XCTAssertEqual(DnsResponseCache.minimumAnswerTTL(from: resp), 120)

        let t0 = Date(timeIntervalSince1970: 1_000_000)
        cache.store(query: q1, response: resp, now: t0)

        let hitAt30 = cache.lookup(query: q2, now: t0.addingTimeInterval(30))
        XCTAssertNotNil(hitAt30)
        XCTAssertEqual(hitAt30?[0], 0x22)
        XCTAssertEqual(hitAt30?[1], 0x22)
        XCTAssertEqual(extractFirstAnswerTTL(from: hitAt30!), 90)

        // Ensure EDNS0 OPT RR flags (last 6 bytes before RDLEN=0) remained 0x00008000 untouched.
        let optFlagsOffset = hitAt30!.count - 6
        XCTAssertEqual(Array(hitAt30![optFlagsOffset..<(optFlagsOffset + 4)]), [0x00, 0x00, 0x80, 0x00])

        // Expired after 120s
        XCTAssertNil(cache.lookup(query: q2, now: t0.addingTimeInterval(121)))
    }

    func testOpenSshPortPoolLeastLoadedAndDnsPort() {
        let pool = OpenSshPortPool(ports: [10001, 10002])
        XCTAssertEqual(pool.count, 2)
        XCTAssertEqual(pool.dnsPort(), 10002)

        let leaseA = pool.beginFlow(on: 10001)
        let leaseB = pool.beginFlow(on: 10001)
        // Lowest active load must pick 10002 rather than 10001
        XCTAssertEqual(pool.nextPort(), 10002)
        XCTAssertEqual(pool.nextPort(), 10002)

        leaseA.end()
        leaseB.end()
        XCTAssertEqual(pool.activeFlowCount(on: 10001), 0)
        pool.add(port: 10003)
        XCTAssertEqual(pool.count, 3)

        pool.remove(port: 10002)
        XCTAssertEqual(pool.allPorts, [10001, 10003])

        pool.replaceAll(ports: [10010])
        XCTAssertEqual(pool.allPorts, [10010])
        XCTAssertEqual(pool.dnsPort(), 10010)
    }

    func testPoolExcludesASpecificWorkerForRetries() {
        let pool = OpenSshPortPool(ports: [10001, 10002])
        // A retry after 10001 failed must land on a different worker.
        XCTAssertEqual(pool.nextPort(excluding: 10001), 10002)
        XCTAssertEqual(pool.nextPort(excluding: 10002), 10001)

        // With a single worker there is nowhere to retry.
        let single = OpenSshPortPool(ports: [10001])
        XCTAssertNil(single.nextPort(excluding: 10001))
        XCTAssertEqual(single.nextPort(excluding: 10002), 10001)
    }

    func testPoolQuarantinesWorkerAfterConsecutiveDialFailures() {
        let pool = OpenSshPortPool(ports: [10001, 10002])
        let t0 = Date(timeIntervalSince1970: 2_000_000)

        // An idle-but-broken worker is the least loaded, so load alone would keep selecting it.
        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            pool.recordDialFailure(on: 10001, now: t0)
        }
        XCTAssertTrue(pool.isQuarantined(10001, now: t0))
        XCTAssertFalse(pool.isQuarantined(10002, now: t0))

        let busy = pool.beginFlow(on: 10002)
        defer { busy.end() }
        XCTAssertEqual(
            pool.nextPort(now: t0),
            10002,
            "a quarantined worker must not be picked merely because it carries no flows"
        )

        // Quarantine lapses on its own so a recovered worker is retried.
        let later = t0.addingTimeInterval(OpenSshPortPool.quarantineSeconds + 1)
        XCTAssertFalse(pool.isQuarantined(10001, now: later))
        XCTAssertEqual(pool.nextPort(now: later), 10001)
    }

    func testPoolQuarantineClearsOnSuccessAndNeedsConsecutiveFailures() {
        let pool = OpenSshPortPool(ports: [10001])
        let t0 = Date(timeIntervalSince1970: 2_000_000)

        pool.recordDialFailure(on: 10001, now: t0)
        pool.recordDialFailure(on: 10001, now: t0)
        XCTAssertFalse(pool.isQuarantined(10001, now: t0), "below the threshold must not quarantine")

        pool.recordDialSuccess(on: 10001)
        XCTAssertEqual(pool.workerHealth(on: 10001)?.consecutiveFailures, 0)
        pool.recordDialFailure(on: 10001, now: t0)
        XCTAssertFalse(pool.isQuarantined(10001, now: t0), "a success must reset the streak")

        // Three failures and one success were recorded.
        let health = pool.workerHealth(on: 10001)
        XCTAssertEqual(health?.dials, 4)
        XCTAssertEqual(health?.failures, 3)
    }

    func testEntirelyUnhealthyPoolStillServesTraffic() {
        let pool = OpenSshPortPool(ports: [10001, 10002])
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        for port in [UInt16(10001), UInt16(10002)] {
            for _ in 0..<OpenSshPortPool.dialFailureThreshold {
                pool.recordDialFailure(on: port, now: t0)
            }
        }
        XCTAssertNotNil(
            pool.nextPort(now: t0),
            "failing closed when every worker is quarantined would break all traffic"
        )
    }

    func testWorkerHealthResetsForReplacementWorkers() {
        let pool = OpenSshPortPool(ports: [10001, 10002])
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            pool.recordDialFailure(on: 10001, now: t0)
        }
        XCTAssertTrue(pool.isQuarantined(10001, now: t0))

        // The worker is replaced and its successor happens to reuse the port number.
        pool.remove(port: 10001)
        pool.add(port: 10001)
        XCTAssertFalse(pool.isQuarantined(10001, now: t0), "a fresh worker must not inherit a quarantine")
        XCTAssertEqual(pool.workerHealth(on: 10001), OpenSshPortPool.WorkerHealth())

        // Likewise after a full pool refresh.
        for _ in 0..<OpenSshPortPool.dialFailureThreshold {
            pool.recordDialFailure(on: 10002, now: t0)
        }
        pool.replaceAll(ports: [10002])
        XCTAssertFalse(pool.isQuarantined(10002, now: t0))

        // Recording against an unknown port is harmless.
        pool.recordDialFailure(on: 9999, now: t0)
        pool.recordDialSuccess(on: 9999)
        XCTAssertNil(pool.workerHealth(on: 9999))
    }

    func testPoolFlowLeaseEndsOnceAndOnDeinit() {
        let pool = OpenSshPortPool(ports: [10001])
        let lease = pool.beginFlow(on: 10001)
        XCTAssertEqual(pool.activeFlowCount(on: 10001), 1)
        lease.end()
        lease.end()
        XCTAssertEqual(pool.activeFlowCount(on: 10001), 0)

        do {
            _ = pool.beginFlow(on: 10001)
        }
        XCTAssertEqual(pool.activeFlowCount(on: 10001), 0, "dropped lease must release its flow")

        var held: PoolFlowLease? = pool.beginFlow(on: 10001)
        XCTAssertEqual(pool.activeFlowCount(on: 10001), 1)
        held = nil
        XCTAssertNil(held)
        XCTAssertEqual(pool.activeFlowCount(on: 10001), 0)
    }

    func testPoolFlowLeaseIgnoresReusedPort() {
        let pool = OpenSshPortPool(ports: [10001, 10002])
        let stale = pool.beginFlow(on: 10001)
        // Worker on 10001 dies and its replacement happens to bind the same port.
        pool.remove(port: 10001)
        pool.add(port: 10001)
        let fresh = pool.beginFlow(on: 10001)
        XCTAssertEqual(pool.activeFlowCount(on: 10001), 1)
        stale.end()
        XCTAssertEqual(pool.activeFlowCount(on: 10001), 1, "old worker's flow must not decrement the replacement")
        fresh.end()
        XCTAssertEqual(pool.activeFlowCount(on: 10001), 0)

        // Full reconnect replaces every worker; leases from before must not affect new counts.
        let beforeReconnect = pool.beginFlow(on: 10002)
        pool.replaceAll(ports: [10002])
        XCTAssertEqual(pool.activeFlowCount(on: 10002), 0)
        let afterReconnect = pool.beginFlow(on: 10002)
        beforeReconnect.end()
        XCTAssertEqual(pool.activeFlowCount(on: 10002), 1)
        afterReconnect.end()

        // Leasing an unregistered port counts nothing and is harmless to end.
        let orphan = pool.beginFlow(on: 9999)
        XCTAssertEqual(pool.activeFlowCount(on: 9999), 0)
        orphan.end()
    }

    func testBatchSshArgsPlaceOptionsBeforeDestination() {
        let interactive = ["-t", "-p", "2222", "-o", "ControlMaster=no", "user@host"]
        let batch = SshTerminalLaunchSpec.batchArgs(fromInteractive: interactive, remoteCommand: "uname -r")
        XCTAssertEqual(batch, ["-p", "2222", "-o", "ControlMaster=no", "-T", "-o", "BatchMode=yes", "user@host", "uname -r"])

        let multiplexed = ["-S", "/tmp/cm.sock", "-p", "22", "-t", "root@vps"]
        let muxBatch = SshTerminalLaunchSpec.batchArgs(fromInteractive: multiplexed, remoteCommand: "id")
        XCTAssertEqual(muxBatch.suffix(2), ["root@vps", "id"])
        XCTAssertFalse(muxBatch.contains("-t"))

        XCTAssertEqual(SshTerminalLaunchSpec.batchArgs(fromInteractive: [], remoteCommand: "id"), [])
    }

    func testWorkerRespawnDelayBacksOffWithCapAndJitter() {
        XCTAssertEqual(VPNManager.workerRespawnDelay(attempt: 0, jitter: 0), 0.5)
        XCTAssertEqual(VPNManager.workerRespawnDelay(attempt: 1, jitter: 0), 1.0)
        XCTAssertEqual(VPNManager.workerRespawnDelay(attempt: 3, jitter: 0), 4.0)
        XCTAssertEqual(VPNManager.workerRespawnDelay(attempt: 6, jitter: 0), 30.0)
        XCTAssertEqual(VPNManager.workerRespawnDelay(attempt: 500, jitter: 0), 30.0)
        XCTAssertEqual(VPNManager.workerRespawnDelay(attempt: -1, jitter: 0), 0.5)
        XCTAssertEqual(VPNManager.workerRespawnDelay(attempt: 2, jitter: 0.2), 2.4, accuracy: 1e-9)
        for _ in 0..<50 {
            let d = VPNManager.workerRespawnDelay(attempt: 10)
            XCTAssertGreaterThanOrEqual(d, 24.0)
            XCTAssertLessThanOrEqual(d, 36.0)
        }

        XCTAssertTrue(VPNManager.shouldAcceptRespawnedWorker(canMaintain: true, expectedEpoch: 2, currentEpoch: 2, activeCount: 1, targetCount: 2))
        XCTAssertFalse(VPNManager.shouldAcceptRespawnedWorker(canMaintain: true, expectedEpoch: 1, currentEpoch: 2, activeCount: 1, targetCount: 2), "stale respawn from before pool refresh must be rejected")
        XCTAssertFalse(VPNManager.shouldAcceptRespawnedWorker(canMaintain: true, expectedEpoch: 2, currentEpoch: 2, activeCount: 2, targetCount: 2), "must not overshoot pool capacity after await")
        XCTAssertFalse(VPNManager.shouldAcceptRespawnedWorker(canMaintain: false, expectedEpoch: 2, currentEpoch: 2, activeCount: 1, targetCount: 2))
    }

    func testReconnectDelayLadderIsSharedAndClamped() {
        // The OpenSSH pool and the CSSH fallback must back off identically.
        XCTAssertEqual(VPNManager.reconnectDelaySeconds(attempt: 0), 1)
        XCTAssertEqual(VPNManager.reconnectDelaySeconds(attempt: 1), 2)
        XCTAssertEqual(VPNManager.reconnectDelaySeconds(attempt: 2), 4)
        XCTAssertEqual(VPNManager.reconnectDelaySeconds(attempt: 3), 8)
        XCTAssertEqual(VPNManager.reconnectDelaySeconds(attempt: 4), 12)
        // Clamped at the top so a long outage retries steadily rather than drifting apart.
        XCTAssertEqual(VPNManager.reconnectDelaySeconds(attempt: 5), 12)
        XCTAssertEqual(VPNManager.reconnectDelaySeconds(attempt: 500), 12)
        XCTAssertEqual(VPNManager.reconnectDelaySeconds(attempt: -3), 1)
    }

    @MainActor
    func testLibsshAwaiterResumesOnceWithRemoteIP() async {
        let awaiter = LibsshConnectAwaiter()
        let parked = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                awaiter.park(cont)
            }
        }
        // Let the task reach its suspension point before reporting the outcome.
        for _ in 0..<10 { await Task.yield() }

        awaiter.finish(remoteIP: "203.0.113.9")
        // A late timeout firing after success must not resume the continuation a second time.
        awaiter.finish(remoteIP: nil)
        awaiter.finish(remoteIP: "198.51.100.1")

        let result = await parked.value
        XCTAssertEqual(result, "203.0.113.9")
    }

    @MainActor
    func testLibsshAwaiterReportsFailure() async {
        let awaiter = LibsshConnectAwaiter()
        let parked = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                awaiter.park(cont)
            }
        }
        for _ in 0..<10 { await Task.yield() }

        awaiter.finish(remoteIP: nil)
        let result = await parked.value
        XCTAssertNil(result, "a failed or timed-out attempt must resume with no remote IP")
    }

    /// Teardown can finish an awaiter before the reconnect loop parks on it; parking afterwards
    /// must resume immediately rather than hang forever.
    @MainActor
    func testLibsshAwaiterFinishedBeforeParkDoesNotHang() async {
        let awaiter = LibsshConnectAwaiter()
        awaiter.finish(remoteIP: "203.0.113.9")

        let result = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            awaiter.park(cont)
        }
        XCTAssertNil(result, "an attempt already abandoned must not report success")
    }

    func testNetworkPathChangeRefreshPolicy() {
        let wifi = NetworkPathSnapshot(isUp: true, interfaces: ["en0"])
        let wifiAndEthernet = NetworkPathSnapshot(isUp: true, interfaces: ["en0", "en7"])
        let ethernet = NetworkPathSnapshot(isUp: true, interfaces: ["en7"])
        let down = NetworkPathSnapshot(isUp: false, interfaces: [])

        // Gaining an interface keeps existing connections usable.
        XCTAssertFalse(NetworkPathSnapshot.requiresWorkerRefresh(from: wifi, to: wifiAndEthernet))
        // Losing an interface may strand workers bound to it.
        XCTAssertTrue(NetworkPathSnapshot.requiresWorkerRefresh(from: wifiAndEthernet, to: ethernet))
        XCTAssertTrue(NetworkPathSnapshot.requiresWorkerRefresh(from: wifi, to: ethernet))
        // Nothing to do while offline; refresh once the path returns.
        XCTAssertFalse(NetworkPathSnapshot.requiresWorkerRefresh(from: wifi, to: down))
        XCTAssertTrue(NetworkPathSnapshot.requiresWorkerRefresh(from: down, to: wifi))
        XCTAssertFalse(NetworkPathSnapshot.requiresWorkerRefresh(from: wifi, to: wifi))
        XCTAssertEqual(wifiAndEthernet.summary, "up:en0,en7")

        let upNoUplink = NetworkPathSnapshot(isUp: true, interfaces: [])
        XCTAssertFalse(NetworkPathSnapshot.requiresWorkerRefresh(from: wifi, to: upNoUplink), "do not refresh while no physical uplink exists")
        XCTAssertTrue(NetworkPathSnapshot.requiresWorkerRefresh(from: upNoUplink, to: wifi), "must refresh when physical uplink returns even while utun kept isUp true")

        let filtered = NetworkPathSnapshot.uplinkInterfaces(
            from: ["lo0", "awdl0", "llw0", "ap1", "nan0", "anpi0", "bridge0", "utun2", "en0", "en7", "pdp_ip0"]
        )
        XCTAssertEqual(filtered, Set(["en0", "en7", "pdp_ip0"]))
    }

    func testBuildConnectPacket() {
        let v4 = Socks5Dialer.buildConnectPacket(host: "1.2.3.4", port: 443)
        XCTAssertEqual(v4, Data([0x05, 0x01, 0x00, 0x01, 1, 2, 3, 4, 0x01, 0xbb]))

        let domain = Socks5Dialer.buildConnectPacket(host: "example.com", port: 80)
        XCTAssertEqual(domain?.prefix(5), Data([0x05, 0x01, 0x00, 0x03, 11]))
        XCTAssertEqual(domain?.suffix(2), Data([0x00, 0x50]))

        let v6 = Socks5Dialer.buildConnectPacket(host: "2001:db8::1", port: 443)
        XCTAssertEqual(v6?.count, 22)
        XCTAssertEqual(v6?[3], 0x04)

        XCTAssertNil(Socks5Dialer.buildConnectPacket(host: "example.com", port: 0))
    }

    func testAskpassEnvUsesSecretFileNotEnvVar() throws {
        var env: [String: String] = ["SWIFTSSHVPN_ASKPASS_SECRET": "stale"]
        let dir = try OpenSshTunnelProcess.createAskpassEnv(secret: "s3cr3t!", env: &env)
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertNil(env["SWIFTSSHVPN_ASKPASS_SECRET"])
        let secretPath = try XCTUnwrap(env["SWIFTSSHVPN_ASKPASS_FILE"])
        let content = try String(contentsOfFile: secretPath, encoding: .utf8)
        XCTAssertEqual(content, "s3cr3t!\n")
    }

    func testVPNProfileBackwardCompatibleDecode() throws {
        let legacyJSON = """
        {
          "name": "Legacy",
          "hostname": "1.2.3.4",
          "port": 22,
          "username": "ubuntu",
          "authMode": "SSH Key",
          "privateKeyPath": "",
          "socksPort": 1088,
          "enableFullVPN": true
        }
        """
        let profile = try JSONDecoder().decode(VPNProfile.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(profile.sshPoolSize, 2)
        XCTAssertEqual(profile.proxyMode, .fullVPN)
        XCTAssertEqual(profile.httpProxyPort, 1089)
        XCTAssertEqual(profile.dnsServers, ["1.1.1.1", "8.8.8.8"])
        XCTAssertFalse(profile.enableUdpRelay)
        XCTAssertEqual(profile.udpgwPort, 7300)
        XCTAssertTrue(profile.autoReconnect)
        XCTAssertTrue(profile.bypassLAN)
        XCTAssertFalse(profile.bypassChinaIPs)
        XCTAssertFalse(profile.killSwitch)
        XCTAssertFalse(profile.systemKillSwitch)
        XCTAssertFalse(profile.allowPacDirectFallback)
        XCTAssertFalse(profile.blockIPv6Dns)
        XCTAssertEqual(profile.reconnectMaxDelaySeconds, 12)
        XCTAssertEqual(profile.autoFailoverAfterAttempts, 3)
        XCTAssertEqual(profile.hevConfig, .default)

        let legacyLocalOnlyJSON = """
        {
          "name": "Local",
          "hostname": "1.2.3.4",
          "username": "ubuntu",
          "enableFullVPN": false
        }
        """
        let localProfile = try JSONDecoder().decode(VPNProfile.self, from: Data(legacyLocalOnlyJSON.utf8))
        XCTAssertEqual(localProfile.proxyMode, .localOnly)
    }

    func testSshKeepaliveDefaultsClampAndPersist() throws {
        XCTAssertEqual(SshKeepaliveSettings.default.intervalSeconds, 10)
        XCTAssertEqual(SshKeepaliveSettings.default.countMax, 3)
        XCTAssertEqual(SshKeepaliveSettings.default.deadlineSeconds, 30)
        XCTAssertEqual(
            SshKeepaliveSettings.default.sshOptions,
            ["-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3"]
        )

        let clampedLow = SshKeepaliveSettings(intervalSeconds: 0, countMax: -4)
        XCTAssertEqual(clampedLow.intervalSeconds, SshKeepaliveSettings.intervalRange.lowerBound)
        XCTAssertEqual(clampedLow.countMax, SshKeepaliveSettings.countMaxRange.lowerBound)
        let clampedHigh = SshKeepaliveSettings(intervalSeconds: 9999, countMax: 99)
        XCTAssertEqual(clampedHigh.intervalSeconds, SshKeepaliveSettings.intervalRange.upperBound)
        XCTAssertEqual(clampedHigh.countMax, SshKeepaliveSettings.countMaxRange.upperBound)

        // Profiles saved before the setting existed get the conservative default.
        let legacy = try JSONDecoder().decode(
            VPNProfile.self,
            from: Data(#"{"name":"Old","hostname":"1.2.3.4","username":"u"}"#.utf8)
        )
        XCTAssertEqual(legacy.sshKeepalive, .default)

        // Custom values round-trip; out-of-range stored values are clamped on load.
        var profile = VPNProfile()
        profile.sshKeepaliveIntervalSeconds = 20
        profile.sshKeepaliveCountMax = 4
        let decoded = try JSONDecoder().decode(VPNProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(decoded.sshKeepalive, SshKeepaliveSettings(intervalSeconds: 20, countMax: 4))

        let outOfRange = try JSONDecoder().decode(
            VPNProfile.self,
            from: Data(#"{"name":"X","sshKeepaliveIntervalSeconds":1,"sshKeepaliveCountMax":50}"#.utf8)
        )
        XCTAssertEqual(outOfRange.sshKeepaliveIntervalSeconds, SshKeepaliveSettings.intervalRange.lowerBound)
        XCTAssertEqual(outOfRange.sshKeepaliveCountMax, SshKeepaliveSettings.countMaxRange.upperBound)
    }

    func testIdleTimeoutMinutesMapsToHevReadWriteTimeout() {
        var profile = VPNProfile()
        XCTAssertEqual(profile.idleTimeoutMinutes, 60)
        profile.idleTimeoutMinutes = 30
        XCTAssertEqual(profile.hevConfig.readWriteTimeoutMs, 1_800_000)
        profile.idleTimeoutMinutes = 500
        XCTAssertEqual(profile.idleTimeoutMinutes, 60)
        profile.idleTimeoutMinutes = 0
        XCTAssertEqual(profile.idleTimeoutMinutes, 1)
    }

    func testSplitTunnelCIDRValidationAndChinaList() {
        XCTAssertEqual(SplitTunnelCIDR.normalize("192.168.1.42/24"), "192.168.1.0/24")
        XCTAssertEqual(SplitTunnelCIDR.normalize("1.2.3.4"), "1.2.3.4/32")
        XCTAssertEqual(SplitTunnelCIDR.normalize("2001:db8::/32"), "2001:db8::/32")
        XCTAssertNil(SplitTunnelCIDR.normalize("1.2.3.4/33"))
        XCTAssertNil(SplitTunnelCIDR.normalize("1.2.3.4; rm -rf /"))

        let parsed = SplitTunnelCIDR.parseList("10.0.0.1, 10.0.0.2/32; invalid $(whoami)\n172.16.0.5/12")
        XCTAssertEqual(parsed, ["10.0.0.1/32", "10.0.0.2/32", "172.16.0.0/12"])

        let china = SplitTunnelCIDR.loadBundledChinaIPv4CIDRs()
        XCTAssertGreaterThan(china.count, 4000)
        XCTAssertFalse(china.contains("1.1.1.1/32"))
        XCTAssertFalse(china.contains("8.8.8.8/32"))
    }

    func testVPNProfilePresetsAndConfigurationWarnings() {
        var profile = VPNProfile.recommendedDefault()
        XCTAssertEqual(profile.matchingPreset, .recommended)
        XCTAssertEqual(profile.proxyMode, .fullVPN)
        XCTAssertTrue(profile.autoReconnect)
        XCTAssertTrue(profile.killSwitch)
        XCTAssertFalse(profile.systemKillSwitch)
        XCTAssertFalse(profile.allowPacDirectFallback)
        XCTAssertFalse(profile.enableUdpRelay)
        XCTAssertTrue(profile.blockIPv6Dns)
        XCTAssertTrue(profile.bypassLAN)
        XCTAssertFalse(profile.bypassChinaIPs)
        XCTAssertTrue(profile.configurationWarnings().isEmpty)

        profile.apply(preset: .chinaSplitTunnel)
        XCTAssertEqual(profile.matchingPreset, .chinaSplitTunnel)
        XCTAssertTrue(profile.bypassChinaIPs)
        XCTAssertFalse(profile.systemKillSwitch)
        XCTAssertTrue(profile.configurationWarnings().isEmpty)

        profile.apply(preset: .strictKillSwitch)
        XCTAssertEqual(profile.matchingPreset, .strictKillSwitch)
        XCTAssertTrue(profile.systemKillSwitch)
        XCTAssertTrue(profile.configurationWarnings().contains { $0.contains("Tailscale") })

        profile.apply(preset: .systemProxy)
        XCTAssertEqual(profile.matchingPreset, .systemProxy)
        XCTAssertEqual(profile.proxyMode, .systemProxy)
        XCTAssertTrue(profile.configurationWarnings().isEmpty)

        profile.apply(preset: .recommended)
        profile.enableUdpRelay = true
        profile.blockIPv6Dns = false
        profile.allowPacDirectFallback = true
        XCTAssertNil(profile.matchingPreset)
        let warnings = profile.configurationWarnings()
        XCTAssertEqual(warnings.count, 3)
    }

    func testSshConfigParser() {
        let cfg = """
        # Global defaults
        Host *
            User ops
            IdentityAgent "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"

        Host prod-edge *.ignored
            HostName 203.0.113.10
            Port 2222
            ProxyJump bastion@198.51.100.1:22
            IdentityFile ~/.ssh/id_ed25519_sk

        Host db-tunnel
            HostName 198.51.100.55
            User ubuntu
        """
        let home = URL(fileURLWithPath: "/Users/testuser")
        let entries = SshConfigParser.parse(contents: cfg, homeDirectory: home)
        XCTAssertEqual(entries.count, 2)

        let edge = entries[0]
        XCTAssertEqual(edge.alias, "prod-edge")
        XCTAssertEqual(edge.hostname, "203.0.113.10")
        XCTAssertEqual(edge.port, 2222)
        XCTAssertEqual(edge.username, "ops")
        XCTAssertEqual(edge.proxyJump, "bastion@198.51.100.1:22")
        XCTAssertEqual(edge.identityFile, "/Users/testuser/.ssh/id_ed25519_sk")
        XCTAssertEqual(edge.identityAgent, "/Users/testuser/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock")

        let db = entries[1]
        XCTAssertEqual(db.alias, "db-tunnel")
        XCTAssertEqual(db.port, 22)
        XCTAssertEqual(db.username, "ubuntu")
    }

    func testHttpProxyParserAndPac() {
        let connectReq = Data("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\nhello".utf8)
        XCTAssertEqual(
            HttpProxyServer.parseRequestHeader(connectReq),
            .connect(host: "example.com", port: 443, leftover: Data("hello".utf8))
        )

        let pacReq = Data("GET /proxy.pac HTTP/1.1\r\nHost: 127.0.0.1:1089\r\n\r\n".utf8)
        XCTAssertEqual(HttpProxyServer.parseRequestHeader(pacReq), .pac)

        let forwardReq = Data("GET http://example.org/test?a=1 HTTP/1.1\r\nHost: example.org\r\nProxy-Connection: keep-alive\r\n\r\n".utf8)
        if case .forward(let host, let port, let header, _) = HttpProxyServer.parseRequestHeader(forwardReq) {
            XCTAssertEqual(host, "example.org")
            XCTAssertEqual(port, 80)
            let headerStr = String(data: header, encoding: .utf8) ?? ""
            XCTAssertTrue(headerStr.hasPrefix("GET /test?a=1 HTTP/1.1\r\n"))
            XCTAssertTrue(headerStr.contains("Connection: keep-alive"))
            XCTAssertFalse(headerStr.contains("Proxy-Connection:"))
        } else {
            XCTFail("Expected .forward request")
        }

        let pac = HttpProxyServer.generatePacScript(socksPort: 1088, httpPort: 1089, bypassLAN: true, customBypassCIDRs: ["198.51.100.0/24"])
        XCTAssertTrue(pac.contains("\"SOCKS5 127.0.0.1:1088; PROXY 127.0.0.1:1089\""))
        XCTAssertFalse(pac.contains("PROXY 127.0.0.1:1089; DIRECT"))
        XCTAssertTrue(pac.contains("192.168.0.0"))
        XCTAssertTrue(pac.contains("198.51.100.0', '255.255.255.0'"))

        let optInPac = HttpProxyServer.generatePacScript(
            socksPort: 1088,
            httpPort: 1089,
            bypassLAN: true,
            customBypassCIDRs: [],
            allowDirectFallback: true
        )
        XCTAssertTrue(optInPac.contains("SOCKS5 127.0.0.1:1088; PROXY 127.0.0.1:1089; DIRECT"))
    }

    func testTrafficShardAndDnsValidation() {
        let shard = TrafficShard()
        shard.add(sent: 100, received: 250)
        shard.add(sent: 50, received: 75)
        let first = shard.drain()
        XCTAssertEqual(first.sent, 150)
        XCTAssertEqual(first.received, 325)
        let empty = shard.drain()
        XCTAssertEqual(empty.sent, 0)
        XCTAssertEqual(empty.received, 0)

        let parsedDns = SplitTunnelCIDR.parseIPv4List("9.9.9.9, 1.0.0.1; bad$(id) 2001:db8::1 9.9.9.9")
        XCTAssertEqual(parsedDns, ["9.9.9.9", "1.0.0.1"])
    }

    func testUdpgwFrameEncodeDecode() {
        let ipv4Addr = UdpgwAddress.ipv4(Data([142, 250, 190, 78]))
        let f1 = UdpgwProtocol.encodeFrame(flags: 0, connId: 42, address: ipv4Addr, port: 443, payload: Data("quic-ping".utf8))
        let ipv6Bytes = Data([0x20, 0x01, 0x48, 0x60, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x88, 0x88])
        let f2 = UdpgwProtocol.encodeFrame(flags: 0, connId: 99, address: .ipv6(ipv6Bytes), port: 5000, payload: Data([1, 2, 3]))
        let ka = UdpgwProtocol.encodeFrame(flags: UdpgwProtocol.flagKeepalive, connId: 0, address: .ipv4(Data([0, 0, 0, 0])), port: 0, payload: Data())

        var stream = Data()
        stream.append(f1.prefix(6))
        XCTAssertTrue(UdpgwProtocol.extractFrames(from: &stream).isEmpty)

        stream.append(f1.dropFirst(6))
        stream.append(ka)
        stream.append(f2)

        let decoded = UdpgwProtocol.extractFrames(from: &stream)
        XCTAssertTrue(stream.isEmpty)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].connId, 42)
        XCTAssertEqual(decoded[0].address, ipv4Addr)
        XCTAssertEqual(decoded[0].port, 443)
        XCTAssertEqual(decoded[0].payload, Data("quic-ping".utf8))
        XCTAssertEqual(decoded[1].connId, 99)
        XCTAssertEqual(decoded[1].address, .ipv6(ipv6Bytes))
        XCTAssertEqual(decoded[1].port, 5000)
        XCTAssertEqual(decoded[1].payload, Data([1, 2, 3]))

        let socksReply = UdpgwProtocol.buildSocks5UdpReply(from: decoded[0])
        XCTAssertEqual(socksReply.prefix(4), Data([0x00, 0x00, 0x00, 0x01]))
        XCTAssertEqual(socksReply.dropFirst(4).prefix(4), Data([142, 250, 190, 78]))
        XCTAssertEqual(socksReply.dropFirst(8).prefix(2), Data([0x01, 0xbb]))
        XCTAssertEqual(socksReply.dropFirst(10), Data("quic-ping".utf8))
    }

    func testSocks5ServerUdpgwEndToEndRoundtrip() throws {
        func bindEphemeralLoopbackTcp() throws -> (fd: Int32, port: UInt16) {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(fd, 0)
            var one: Int32 = 1
            Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = 0
            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            XCTAssertEqual(bindRes, 0)
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            return (fd, UInt16(bigEndian: bound.sin_port))
        }

        // 1. Mock OpenSSH -D SOCKS5 server + upstream badvpn-udpgw server
        let mock = try bindEphemeralLoopbackTcp()
        XCTAssertEqual(Darwin.listen(mock.fd, 8), 0)
        defer { Darwin.close(mock.fd) }

        let mockQueue = DispatchQueue(label: "test.mock.udpgw.server", attributes: .concurrent)
        mockQueue.async {
            while true {
                var caddr = sockaddr_in()
                var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let cfd = withUnsafeMutablePointer(to: &caddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(mock.fd, $0, &clen)
                    }
                }
                if cfd < 0 { break }
                mockQueue.async {
                    defer { Darwin.close(cfd) }
                    var buf = [UInt8](repeating: 0, count: 4096)
                    var rx = Data()
                    func recvAtLeast(_ count: Int) -> Bool {
                        while rx.count < count {
                            let n = Darwin.recv(cfd, &buf, buf.count, 0)
                            if n <= 0 { return false }
                            rx.append(buf, count: n)
                        }
                        return true
                    }

                    // SOCKS5 method negotiation (may be pipelined with CONNECT)
                    guard recvAtLeast(2), rx[rx.startIndex] == 0x05 else { return }
                    let nMethods = Int(rx[rx.startIndex + 1])
                    guard recvAtLeast(2 + nMethods) else { return }
                    rx = Data(rx.dropFirst(2 + nMethods))
                    let okAuth: [UInt8] = [0x05, 0x00]
                    _ = Darwin.send(cfd, okAuth, okAuth.count, 0)

                    // SOCKS5 CONNECT 127.0.0.1:7300
                    guard recvAtLeast(10), rx[rx.startIndex] == 0x05, rx[rx.startIndex + 1] == 0x01 else { return }
                    rx = Data(rx.dropFirst(10))
                    let okConn: [UInt8] = [0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
                    _ = Darwin.send(cfd, okConn, okConn.count, 0)

                    // udpgw frame echo loop
                    while true {
                        let frames = UdpgwProtocol.extractFrames(from: &rx)
                        for frame in frames {
                            let reply = UdpgwProtocol.encodeFrame(
                                flags: 0,
                                connId: frame.connId,
                                address: frame.address,
                                port: frame.port,
                                payload: Data("ntp-reply".utf8)
                            )
                            _ = reply.withUnsafeBytes { ptr in
                                Darwin.send(cfd, ptr.baseAddress, reply.count, 0)
                            }
                        }
                        let nr = Darwin.recv(cfd, &buf, buf.count, 0)
                        if nr <= 0 { break }
                        rx.append(buf, count: nr)
                    }
                }
            }
        }

        // 2. Start real Socks5Server wired to the mock OpenSSH pool with UDP relay enabled
        let reserved = try bindEphemeralLoopbackTcp()
        let socksPort = reserved.port
        Darwin.close(reserved.fd)

        let pool = OpenSshPortPool(ports: [mock.port])
        let readyExp = expectation(description: "udpgw detected")
        let server = Socks5Server(
            port: socksPort,
            transport: .openSsh(pool: pool, log: { msg in
                if msg.contains("full UDP relay enabled") {
                    readyExp.fulfill()
                }
            }),
            dnsServers: ["1.1.1.1"],
            enableUdpRelay: true,
            udpgwPort: 7300
        )
        try server.start()
        defer { server.stop() }

        wait(for: [readyExp], timeout: 3.0)

        // 3. Open SOCKS5 UDP ASSOCIATE control TCP socket
        let ctrlFd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(ctrlFd, 0)
        defer { Darwin.close(ctrlFd) }

        var socksAddr = sockaddr_in()
        socksAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        socksAddr.sin_family = sa_family_t(AF_INET)
        socksAddr.sin_addr.s_addr = inet_addr("127.0.0.1")
        socksAddr.sin_port = socksPort.bigEndian
        let connRes = withUnsafePointer(to: &socksAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(ctrlFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(connRes, 0)

        let greeting: [UInt8] = [0x05, 0x01, 0x00]
        XCTAssertEqual(Darwin.send(ctrlFd, greeting, greeting.count, 0), greeting.count)
        var gResp = [UInt8](repeating: 0, count: 2)
        XCTAssertEqual(Darwin.recv(ctrlFd, &gResp, 2, 0), 2)
        XCTAssertEqual(gResp, [0x05, 0x00])

        let assocReq: [UInt8] = [0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        XCTAssertEqual(Darwin.send(ctrlFd, assocReq, assocReq.count, 0), assocReq.count)
        var assocResp = [UInt8](repeating: 0, count: 10)
        XCTAssertEqual(Darwin.recv(ctrlFd, &assocResp, 10, 0), 10)
        XCTAssertEqual(assocResp[1], 0x00)
        let udpRelayPort = (UInt16(assocResp[8]) << 8) | UInt16(assocResp[9])
        XCTAssertGreaterThan(udpRelayPort, 0)

        // 4. Send a non-53 UDP datagram (203.0.113.5:123) and verify reply returns from udpgw via PosixStream
        let udpFd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(udpFd, 0)
        defer { Darwin.close(udpFd) }

        var tv = timeval(tv_sec: 1, tv_usec: 0)
        Darwin.setsockopt(udpFd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var relayAddr = sockaddr_in()
        relayAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        relayAddr.sin_family = sa_family_t(AF_INET)
        relayAddr.sin_addr.s_addr = inet_addr("127.0.0.1")
        relayAddr.sin_port = udpRelayPort.bigEndian

        var pkt = Data([0x00, 0x00, 0x00, 0x01, 203, 0, 113, 5, 0x00, 0x7b])
        pkt.append(Data("ntp-probe".utf8))
        let sent = pkt.withUnsafeBytes { ptr in
            withUnsafePointer(to: &relayAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(udpFd, ptr.baseAddress, pkt.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        XCTAssertEqual(sent, pkt.count)

        var recvBuf = [UInt8](repeating: 0, count: 256)
        let recvd = Darwin.recv(udpFd, &recvBuf, recvBuf.count, 0)
        XCTAssertEqual(recvd, 10 + "ntp-reply".utf8.count)
        let replyData = Data(recvBuf.prefix(max(0, recvd)))
        XCTAssertEqual(replyData.prefix(10), Data([0x00, 0x00, 0x00, 0x01, 203, 0, 113, 5, 0x00, 0x7b]))
        XCTAssertEqual(replyData.dropFirst(10), Data("ntp-reply".utf8))
    }

    /// Round 4 on the Mac: hev kept every DNS flow's association, and one of lwIP's 1,024 UDP
    /// slots, for its 10-minute timeout; once they ran out, all UDP DNS failed for up to 10
    /// minutes while TCP worked. The server now closes each association after a short lifetime.
    func testUdpAssociationControlConnectionClosesAfterItsLifetime() throws {
        XCTAssertEqual(Socks5Server.defaultUdpAssociationLifetime(relaysNonDnsUdp: false), 10)
        XCTAssertGreaterThan(
            Socks5Server.defaultUdpAssociationLifetime(relaysNonDnsUdp: false),
            Socks5Server.defaultDnsQueryDeadline,
            "an association must outlive the DNS answer it waits for, SERVFAIL included"
        )
        XCTAssertEqual(Socks5Server.defaultUdpAssociationLifetime(relaysNonDnsUdp: true), 120)

        let open = try timeUdpAssociation(lifetime: 0.4, killSwitchBlocking: false)
        XCTAssertGreaterThanOrEqual(open, 0.25, "closed before its lifetime")
        XCTAssertLessThan(open, 2.5)
    }

    /// Rounds 7 and 8 on the Mac: hev held 1,696 and then 1,894 UDP sockets while the kill
    /// switch blocked. Queries then get SERVFAIL after `killSwitchDnsAnswerDelay`, so an
    /// association opened while it blocks closes after `killSwitchUdpAssociationLifetime`, which
    /// leaves that answer time to arrive.
    func testUdpAssociationOpenedUnderTheKillSwitchClosesSooner() throws {
        XCTAssertEqual(Socks5Server.killSwitchUdpAssociationLifetime, 1.0)
        XCTAssertGreaterThan(Socks5Server.killSwitchUdpAssociationLifetime,
                             Socks5Server.killSwitchDnsAnswerDelay + 0.25,
                             "the delayed SERVFAIL must arrive before the association ends")
        XCTAssertEqual(Socks5Server.udpAssociationLifetime(base: 10, killSwitchBlocking: true), 1.0)
        XCTAssertEqual(Socks5Server.udpAssociationLifetime(base: 10, killSwitchBlocking: false), 10)
        XCTAssertEqual(Socks5Server.udpAssociationLifetime(base: 0.2, killSwitchBlocking: true), 0.2,
                       "never longer than the configured lifetime")

        let open = try timeUdpAssociation(lifetime: 30, killSwitchBlocking: true)
        XCTAssertGreaterThanOrEqual(open, 0.8, "closed before its lifetime")
        XCTAssertLessThan(open, 3.5, "an association opened under the kill switch must not live 30 s")
    }

    /// Round 8 could not tell what opened hundreds of associations a second under the kill
    /// switch; these counters go into the support bundle.
    func testUdpAssociationCountersTrackOpenAndPeak() {
        let metrics = RuntimeMetricsCollector()
        metrics.recordUdpAssociationOpened(whileBlocked: false)
        metrics.recordUdpAssociationOpened(whileBlocked: true)
        metrics.recordUdpAssociationOpened(whileBlocked: true)
        metrics.recordUdpAssociationClosed()
        metrics.recordUdpAssociationClosed()
        metrics.recordUdpAssociationOpened(whileBlocked: false)
        metrics.recordUdpNonDnsDropped()
        metrics.recordDnsKillSwitchAnswer()
        var snap = metrics.buildSnapshot(bytesSent: 0, bytesReceived: 0, workers: [])
        XCTAssertEqual(snap.udpAssociations, 4)
        XCTAssertEqual(snap.udpAssociationsWhileBlocked, 2)
        XCTAssertEqual(snap.udpAssociationsOpen, 2)
        XCTAssertEqual(snap.udpAssociationsPeak, 3)
        XCTAssertEqual(snap.udpNonDnsDropped, 1)
        XCTAssertEqual(snap.dnsKillSwitchAnswers, 1)

        metrics.recordUdpAssociationClosed()
        metrics.recordUdpAssociationClosed()
        metrics.recordUdpAssociationClosed()
        snap = metrics.buildSnapshot(bytesSent: 0, bytesReceived: 0, workers: [])
        XCTAssertEqual(snap.udpAssociationsOpen, 0, "never below zero")

        metrics.recordUdpAssociationOpened(whileBlocked: false)
        metrics.reset()
        snap = metrics.buildSnapshot(bytesSent: 0, bytesReceived: 0, workers: [])
        XCTAssertEqual(snap.udpAssociations, 0)
        XCTAssertEqual(snap.udpAssociationsOpen, 1, "a reset keeps associations that are still open")
        XCTAssertEqual(snap.udpAssociationsPeak, 1)
    }

    /// Opens one UDP association the way hev does and returns how long the server kept its
    /// control connection open.
    private func timeUdpAssociation(lifetime: TimeInterval, killSwitchBlocking: Bool) throws -> TimeInterval {
        let probeFd = try Socks5Dialer.createLoopbackListener(port: 0)
        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(probeFd, $0, &boundLen)
            }
        }
        let socksPort = UInt16(bigEndian: bound.sin_port)
        Darwin.close(probeFd)

        let server = Socks5Server(
            port: socksPort,
            transport: .openSsh(pool: OpenSshPortPool(ports: [1]), log: { _ in }),
            udpAssociationLifetime: lifetime
        )
        try server.start()
        defer { server.stop() }
        if killSwitchBlocking { server.setKillSwitchBlocking(true) }

        let ctrlFd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(ctrlFd, 0)
        defer { Darwin.close(ctrlFd) }
        var socksAddr = sockaddr_in()
        socksAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        socksAddr.sin_family = sa_family_t(AF_INET)
        socksAddr.sin_addr.s_addr = inet_addr("127.0.0.1")
        socksAddr.sin_port = socksPort.bigEndian
        let connRes = withUnsafePointer(to: &socksAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(ctrlFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(connRes, 0)
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        Darwin.setsockopt(ctrlFd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let greeting: [UInt8] = [0x05, 0x01, 0x00]
        XCTAssertEqual(Darwin.send(ctrlFd, greeting, greeting.count, 0), greeting.count)
        var gResp = [UInt8](repeating: 0, count: 2)
        XCTAssertEqual(Darwin.recv(ctrlFd, &gResp, 2, 0), 2)
        XCTAssertEqual(gResp, [0x05, 0x00])

        // hev's request names no address (0.0.0.0:0).
        let assocReq: [UInt8] = [0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        XCTAssertEqual(Darwin.send(ctrlFd, assocReq, assocReq.count, 0), assocReq.count)
        var assocResp = [UInt8](repeating: 0, count: 10)
        XCTAssertEqual(Darwin.recv(ctrlFd, &assocResp, 10, MSG_WAITALL), 10)
        XCTAssertEqual(assocResp[1], 0x00)
        let associatedAt = Date()

        var buf = [UInt8](repeating: 0, count: 16)
        let n = Darwin.recv(ctrlFd, &buf, buf.count, 0)
        XCTAssertEqual(n, 0, "the server should end the association by closing its control connection")
        return Date().timeIntervalSince(associatedAt)
    }

    func testHttpProxyServerImmediateRebindOnSamePortSucceeds() throws {
        let probeFd = try Socks5Dialer.createLoopbackListener(port: 0)
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(probeFd, $0, &len)
            }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        Darwin.close(probeFd)

        let transport = TunnelTransport.openSsh(pool: OpenSshPortPool(ports: [1]), log: { _ in })
        let first = HttpProxyServer(port: port, socksPort: 1088, transport: transport, onTraffic: { _, _, _ in })
        try first.start()
        // Immediately stop and rebind on the same port (as CSSH reconnect does) before the
        // previous DispatchSource cancel handler has finished closing the old descriptor.
        first.stop()

        let second = HttpProxyServer(port: port, socksPort: 1088, transport: transport, onTraffic: { _, _, _ in })
        defer { second.stop() }
        XCTAssertNoThrow(try second.start())
    }

    func testDisconnectLogRecorderAppendsAndRotates() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftsshvpn-logtest-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let logFile = dir.appendingPathComponent("logs/disconnects.log")

        let first = DisconnectLogRecorder.formatRecord(
            event: "worker_exit",
            reason: "worker :12345 exited (code 255)",
            profileName: "Tokyo",
            endpoint: "ubuntu@203.0.113.10:22",
            mode: "Full VPN (utun)",
            utunName: "utun8",
            bytesSent: 1024,
            bytesReceived: 2048,
            logs: ["[12:00:00] connected", "[12:00:10] worker exited"]
        )
        try DisconnectLogRecorder.appendSnapshot(first, to: logFile, maxBytes: 10_000)
        let middle = DisconnectLogRecorder.formatRecord(
            event: "pool_refresh",
            reason: "network path changed",
            profileName: "Tokyo",
            endpoint: "ubuntu@203.0.113.10:22",
            mode: "Full VPN (utun)",
            utunName: "utun8",
            bytesSent: 1500,
            bytesReceived: 3000,
            logs: ["[12:00:15] refreshing pool"]
        )
        try DisconnectLogRecorder.appendSnapshot(middle, to: logFile, maxBytes: 10_000)
        let afterAppend = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertTrue(afterAppend.contains("EVENT: worker_exit"))
        XCTAssertTrue(afterAppend.contains("EVENT: pool_refresh"))

        // Next write with a threshold below the current file size rotates it to disconnects.log.1
        let second = DisconnectLogRecorder.formatRecord(
            event: "error_disconnect",
            reason: "OpenSSH exited (255)",
            profileName: "Tokyo",
            endpoint: "ubuntu@203.0.113.10:22",
            mode: "Full VPN (utun)",
            utunName: "utun8",
            bytesSent: 4096,
            bytesReceived: 8192,
            logs: ["[12:00:20] disconnected"]
        )
        try DisconnectLogRecorder.appendSnapshot(second, to: logFile, maxBytes: 200)

        let rotated = try String(contentsOf: logFile.appendingPathExtension("1"), encoding: .utf8)
        let current = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertTrue(rotated.contains("EVENT: worker_exit"))
        XCTAssertTrue(rotated.contains("EVENT: pool_refresh"))
        XCTAssertTrue(current.contains("EVENT: error_disconnect"))
        XCTAssertFalse(current.contains("EVENT: worker_exit"))

        let resolved = DisconnectLogRecorder.resolvedRepoRoot(
            bundleURL: URL(fileURLWithPath: "/Applications/SwiftSshVPN.app"),
            sourceRootOverride: dir.path
        )
        XCTAssertEqual(resolved?.standardizedFileURL, dir.standardizedFileURL)
    }

    func testDnsQuestionTypeAndSyntheticReplies() {
        let aQuery = makeDnsQuery(txid: 0x1234, name: "example.com", qtype: 1)
        let aaaaQuery = makeDnsQuery(txid: 0x5678, name: "example.com", qtype: 28)

        XCTAssertEqual(DnsResponseCache.questionType(from: aQuery), 1)
        XCTAssertEqual(DnsResponseCache.questionType(from: aaaaQuery), 28)

        let servFail = DnsResponseCache.buildErrorResponse(from: aQuery, rcode: 2)
        XCTAssertNotNil(servFail)
        XCTAssertEqual(servFail![0], 0x12)
        XCTAssertEqual(servFail![1], 0x34)
        XCTAssertEqual(servFail![2] & 0x80, 0x80) // QR=1
        XCTAssertEqual(servFail![3] & 0x0f, 2)    // SERVFAIL

        let emptyAAAA = DnsResponseCache.buildErrorResponse(from: aaaaQuery, rcode: 0)
        XCTAssertNotNil(emptyAAAA)
        XCTAssertEqual(emptyAAAA![0], 0x56)
        XCTAssertEqual(emptyAAAA![1], 0x78)
        XCTAssertEqual(emptyAAAA![3] & 0x0f, 0) // NOERROR
        XCTAssertEqual(emptyAAAA![7], 0)        // ANCOUNT = 0
    }

    func testProxyKillSwitchClosesActiveFlowsAndRejectsNewDials() throws {
        let pool = OpenSshPortPool(ports: [65501])
        let transport = TunnelTransport.openSsh(pool: pool, log: { _ in })
        let socksPort = try OpenSshTunnelProcess.pickFreeLoopbackPort()
        let socks = Socks5Server(port: socksPort, transport: transport, blockIPv6Dns: true)
        try socks.start()
        defer { socks.stop() }

        let httpPort = try OpenSshTunnelProcess.pickFreeLoopbackPort()
        let http = HttpProxyServer(port: httpPort, socksPort: socksPort, transport: transport, allowPacDirectFallback: false) { _, _, _ in }
        try http.start()
        defer { http.stop() }

        // Engage strict proxy kill switch: listener remains reachable and must reply immediately
        // with SOCKS5 connection-not-allowed (0x05) instead of dialing upstream.
        socks.setKillSwitchBlocking(true, closeActiveFlows: true)
        http.setKillSwitchBlocking(true, closeActiveFlows: true)

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = socksPort.bigEndian
        let connRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(connRes, 0)

        let greeting: [UInt8] = [5, 1, 0]
        _ = greeting.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, 3) }
        var gReply = [UInt8](repeating: 0, count: 2)
        XCTAssertEqual(Darwin.read(fd, &gReply, 2), 2)
        XCTAssertEqual(gReply, [5, 0])

        let connectReq: [UInt8] = [5, 1, 0, 1, 1, 1, 1, 1, 0, 80]
        _ = connectReq.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, connectReq.count) }
        var cReply = [UInt8](repeating: 0, count: 10)
        let n = Darwin.read(fd, &cReply, 10)
        XCTAssertGreaterThanOrEqual(n, 2)
        XCTAssertEqual(cReply[1], 5) // Connection refused / not allowed by ruleset
    }
}
