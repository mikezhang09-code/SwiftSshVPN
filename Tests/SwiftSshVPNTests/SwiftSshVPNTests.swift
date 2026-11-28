import XCTest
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
        let cache = DnsResponseCache(defaultTtlSeconds: 300)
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

        pool.beginFlow(on: 10001)
        pool.beginFlow(on: 10001)
        // Lowest active load must pick 10002 rather than 10001
        XCTAssertEqual(pool.nextPort(), 10002)
        XCTAssertEqual(pool.nextPort(), 10002)

        pool.endFlow(on: 10001)
        pool.endFlow(on: 10001)
        pool.add(port: 10003)
        XCTAssertEqual(pool.count, 3)

        pool.remove(port: 10002)
        XCTAssertEqual(pool.allPorts, [10001, 10003])

        pool.replaceAll(ports: [10010])
        XCTAssertEqual(pool.allPorts, [10010])
        XCTAssertEqual(pool.dnsPort(), 10010)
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
        XCTAssertTrue(profile.autoReconnect)
        XCTAssertFalse(profile.killSwitch)
    }
}
