import XCTest
@testable import SwiftSshVPN

final class DnsAndUdpTests: XCTestCase {
    private func buildDnsQuery(txid: UInt16 = 0x4242, labels: [String], qtype: UInt16 = 1) -> Data {
        var packet = Data([
            UInt8(txid >> 8), UInt8(txid & 0xff),
            0x01, 0x00,
            0x00, 0x01,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        ])
        for label in labels {
            let bytes = Array(label.utf8)
            packet.append(UInt8(bytes.count))
            packet.append(contentsOf: bytes)
        }
        packet.append(0x00)
        packet.append(contentsOf: [UInt8(qtype >> 8), UInt8(qtype & 0xff), 0x00, 0x01])
        return packet
    }

    private func buildCnameAndAResponse(for query: Data, cnameTTL: UInt32, aTTL: UInt32) -> Data {
        var resp = Data()
        resp.append(query[0])
        resp.append(query[1])
        resp.append(contentsOf: [0x81, 0x80]) // QR=1, RD=1, RA=1, NOERROR
        resp.append(contentsOf: [0x00, 0x01]) // QDCOUNT = 1
        resp.append(contentsOf: [0x00, 0x02]) // ANCOUNT = 2 (CNAME + A)
        resp.append(contentsOf: [0x00, 0x00, 0x00, 0x01]) // NS=0, AR=1 (EDNS OPT)
        resp.append(query[12...])

        // Answer 1: CNAME compressed pointer to QNAME (0xc0 0x0c) -> target compressed 0xc0 0x0c, TTL = cnameTTL
        resp.append(contentsOf: [0xc0, 0x0c, 0x00, 0x05, 0x00, 0x01])
        resp.append(contentsOf: [
            UInt8((cnameTTL >> 24) & 0xff),
            UInt8((cnameTTL >> 16) & 0xff),
            UInt8((cnameTTL >> 8) & 0xff),
            UInt8(cnameTTL & 0xff),
            0x00, 0x02, 0xc0, 0x0c
        ])

        // Answer 2: A record with different TTL = aTTL
        resp.append(contentsOf: [0xc0, 0x0c, 0x00, 0x01, 0x00, 0x01])
        resp.append(contentsOf: [
            UInt8((aTTL >> 24) & 0xff),
            UInt8((aTTL >> 16) & 0xff),
            UInt8((aTTL >> 8) & 0xff),
            UInt8(aTTL & 0xff),
            0x00, 0x04, 93, 184, 216, 34
        ])

        // Additional: EDNS0 OPT (type 41) whose 32-bit field packs flags/extRCODE (must stay untouched)
        resp.append(contentsOf: [
            0x00, 0x00, 41, 0x04, 0xd0, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00
        ])
        return resp
    }

    func testDnsCacheCnameChainMultipleTTLsNxdomainAndEdnsOpt() {
        let cache = DnsResponseCache()
        let now = Date(timeIntervalSince1970: 2_000_000)

        let query = buildDnsQuery(txid: 0x1001, labels: ["cdn", "example", "com"], qtype: 1)
        let cnameResp = buildCnameAndAResponse(for: query, cnameTTL: 120, aTTL: 45)
        XCTAssertEqual(DnsResponseCache.minimumAnswerTTL(from: cnameResp), 45)

        cache.store(query: query, response: cnameResp, now: now)
        let cached = cache.lookup(query: buildDnsQuery(txid: 0x2002, labels: ["CDN", "EXAMPLE", "COM"]), now: now.addingTimeInterval(15))
        XCTAssertNotNil(cached)
        XCTAssertEqual(cached![0], 0x20)
        XCTAssertEqual(cached![1], 0x02)
        // Minimum TTL was 45s -> expires after 45s
        XCTAssertNil(cache.lookup(query: query, now: now.addingTimeInterval(46)))

        // EDNS OPT flags byte at tail must remain unaltered across TTL decrement
        XCTAssertEqual(cached!.suffix(11), cnameResp.suffix(11))

        // NXDOMAIN without an SOA caches only briefly; SERVFAIL must not cache
        let nxQuery = buildDnsQuery(txid: 0x3003, labels: ["missing", "example", "com"])
        let nxResp = DnsResponseCache.buildErrorResponse(from: nxQuery, rcode: 3)!
        cache.store(query: nxQuery, response: nxResp, now: now)
        XCTAssertNotNil(cache.lookup(query: nxQuery, now: now.addingTimeInterval(4)))
        XCTAssertNil(cache.lookup(query: nxQuery, now: now.addingTimeInterval(DnsResponseCache.negativeTtlWithoutSoa + 1)))

        let sfQuery = buildDnsQuery(txid: 0x4004, labels: ["broken", "example", "com"])
        let sfResp = DnsResponseCache.buildErrorResponse(from: sfQuery, rcode: 2)!
        cache.store(query: sfQuery, response: sfResp, now: now)
        XCTAssertNil(cache.lookup(query: sfQuery, now: now.addingTimeInterval(1)))
    }

    func testDnsMalformedCompressionPointerAndTruncatedTcpFrames() {
        // Malformed QNAME with invalid 0x40 label bits must return nil
        var malformed = Data([0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        malformed.append(contentsOf: [0x41, 0x61, 0x00, 0x00, 0x01, 0x00, 0x01])
        XCTAssertNil(DnsResponseCache.questionKey(from: malformed))
        XCTAssertNil(DnsResponseCache.questionType(from: malformed))

        // Truncated compression pointer (0xc0 without offset byte)
        let truncatedPtr = Data([0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xc0])
        XCTAssertNil(DnsResponseCache.questionType(from: truncatedPtr))

        // DnsRelayState handles split RFC 7766 TCP frames and timeout failure transitions
        let relay = DnsRelayState()
        let payload = Data([0xaa, 0xbb, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0])
        XCTAssertNil(relay.appendAndExtract(Data([0x00, UInt8(payload.count)])))
        XCTAssertNil(relay.appendAndExtract(payload.prefix(4)))
        let extracted = relay.appendAndExtract(payload.dropFirst(4))
        XCTAssertEqual(extracted, payload)
        XCTAssertFalse(relay.markFailedIfIncomplete())
    }

    func testDnsResolverHealthRankingFailoverAndIPv6Support() {
        let tracker = DnsResolverHealthTracker(servers: ["1.1.1.1", "8.8.8.8", "2606:4700:4700::1111"])
        tracker.recordSuccess(server: "1.1.1.1", latencyMs: 60)
        tracker.recordSuccess(server: "8.8.8.8", latencyMs: 12)
        tracker.recordSuccess(server: "2606:4700:4700::1111", latencyMs: 30)

        // Fastest healthy resolver wins
        XCTAssertEqual(tracker.selectResolver(preferredHint: nil, excluding: nil), "8.8.8.8")

        // Failing threshold rotates away cleanly
        tracker.recordFailure(server: "8.8.8.8")
        tracker.recordFailure(server: "8.8.8.8")
        XCTAssertEqual(tracker.selectResolver(preferredHint: nil, excluding: nil), "2606:4700:4700::1111")

        // Global IPv6 resolver is preserved, while loopback/link-local/ULA redirect to fallback
        XCTAssertEqual(Socks5Server.resolvePublicDnsHost("2606:4700:4700::1111", fallbackPrimary: "1.1.1.1"), "2606:4700:4700::1111")
        XCTAssertEqual(Socks5Server.resolvePublicDnsHost("::1", fallbackPrimary: "1.1.1.1"), "1.1.1.1")
        XCTAssertEqual(Socks5Server.resolvePublicDnsHost("fe80::1", fallbackPrimary: "1.1.1.1"), "1.1.1.1")
        XCTAssertEqual(Socks5Server.resolvePublicDnsHost("fd00::1", fallbackPrimary: "1.1.1.1"), "1.1.1.1")
        XCTAssertEqual(SplitTunnelCIDR.parseIPList("1.1.1.1, 2606:4700:4700::1111; bad! 1.1.1.1"), ["1.1.1.1", "2606:4700:4700::1111"])
    }

    func testUdpgwBoundaryPayloadsAndMalformedFrames() {
        // Oversized payload > UInt16.max body fails closed (empty Data)
        let huge = Data(repeating: 0xab, count: 65_600)
        XCTAssertTrue(UdpgwProtocol.encodeFrame(connId: 1, address: .ipv4(Data([1, 2, 3, 4])), port: 443, payload: huge).isEmpty)

        // Valid IPv4 max-ish payload + SOCKS5 UDP reply header
        let valid = UdpgwProtocol.encodeFrame(flags: UdpgwProtocol.flagDns, connId: 7, address: .ipv4(Data([8, 8, 8, 8])), port: 53, payload: Data(repeating: 0x01, count: 1200))
        var stream = Data()
        // Prepend corrupt tiny frame (bodyLen=2) followed by valid frame
        stream.append(contentsOf: [0x02, 0x00, 0xaa, 0xbb])
        stream.append(valid)

        let parsed = UdpgwProtocol.extractFrames(from: &stream)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].connId, 7)
        XCTAssertEqual(parsed[0].port, 53)
        XCTAssertEqual(parsed[0].payload.count, 1200)

        let reply = UdpgwProtocol.buildSocks5UdpReply(from: parsed[0])
        XCTAssertEqual(Array(reply.prefix(10)), [0, 0, 0, 1, 8, 8, 8, 8, 0, 53])
    }

    func testSshGAuthoritativeConfigResolutionAgainstTempConfig() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh") else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sshg-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("config")
        let content = """
        Host my-edge
            HostName 203.0.113.55
            Port 2222
            User deploy
            ProxyJump bastion.internal
            IdentityAgent none
        """
        try content.write(to: configURL, atomically: true, encoding: .utf8)

        let parsedList = SshConfigParser.parse(contents: content)
        XCTAssertEqual(parsedList.count, 1)
        let result = SshConfigParser.resolveEffectiveConfig(alias: "my-edge", configFileURL: configURL, timeoutSeconds: 3.0)
        switch result {
        case .success(let eff):
            XCTAssertEqual(eff.hostname, parsedList[0].hostname)
            XCTAssertEqual(eff.port, parsedList[0].port)
            XCTAssertEqual(eff.username, parsedList[0].username)
            XCTAssertEqual(eff.proxyJump, parsedList[0].proxyJump)
            XCTAssertEqual(eff.identityAgent, parsedList[0].identityAgent)
        case .failure(let err):
            XCTFail("Expected ssh -G to succeed: \(err.localizedDescription)")
        }
    }
}
