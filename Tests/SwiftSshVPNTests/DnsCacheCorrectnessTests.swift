import XCTest
@testable import SwiftSshVPN

/// N5: the DNS cache follows each answer's own TTLs, keys on the query flags that change the
/// answer, and never sends a client a UDP reply larger than it accepts.
final class DnsCacheCorrectnessTests: XCTestCase {
    private struct EdnsSpec {
        var udpSize: UInt16 = 1232
        var dnssecOK = false
        var options: [UInt8] = []
    }

    private func encodeName(_ name: String) -> [UInt8] {
        var out: [UInt8] = []
        for label in name.split(separator: ".") {
            let bytes = Array(label.utf8)
            out.append(UInt8(bytes.count))
            out.append(contentsOf: bytes)
        }
        out.append(0)
        return out
    }

    private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xff)] }
    private func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }

    private func optRecord(_ e: EdnsSpec) -> [UInt8] {
        var out: [UInt8] = [0x00]
        out.append(contentsOf: be16(41))
        out.append(contentsOf: be16(e.udpSize))
        out.append(contentsOf: [0x00, 0x00, e.dnssecOK ? 0x80 : 0x00, 0x00])
        out.append(contentsOf: be16(UInt16(e.options.count)))
        out.append(contentsOf: e.options)
        return out
    }

    private func query(
        _ name: String,
        qtype: UInt16 = 1,
        txid: UInt16 = 0x1234,
        rd: Bool = true,
        cd: Bool = false,
        ad: Bool = false,
        edns: EdnsSpec? = nil
    ) -> Data {
        var p: [UInt8] = be16(txid)
        p.append(rd ? 0x01 : 0x00)
        p.append((cd ? 0x10 : 0x00) | (ad ? 0x20 : 0x00))
        for count in [1, 0, 0, edns == nil ? 0 : 1] {
            p.append(contentsOf: be16(UInt16(count)))
        }
        p.append(contentsOf: encodeName(name))
        p.append(contentsOf: be16(qtype))
        p.append(contentsOf: be16(1))
        if let edns { p += optRecord(edns) }
        return Data(p)
    }

    /// A reply echoing `query`'s question, with A answers, an optional SOA in the authority
    /// section (names compressed against the question), and an optional OPT record.
    private func reply(
        to query: Data,
        rcode: UInt8 = 0,
        answerTTLs: [UInt32] = [],
        soa: (ttl: UInt32, minimum: UInt32)? = nil,
        opt: EdnsSpec? = nil,
        truncatedFlag: Bool = false
    ) -> Data {
        let q = Array(query)
        var qEnd = 12
        while q[qEnd] != 0 { qEnd += Int(q[qEnd]) + 1 }
        qEnd += 5
        var p: [UInt8] = Array(q[0..<2])
        p.append(0x81 | (truncatedFlag ? 0x02 : 0x00))
        p.append(0x80 | rcode)
        for count in [1, answerTTLs.count, soa == nil ? 0 : 1, opt == nil ? 0 : 1] {
            p.append(contentsOf: be16(UInt16(count)))
        }
        p += Array(q[12..<qEnd])
        for ttl in answerTTLs {
            p.append(contentsOf: [0xc0, 0x0c])
            p.append(contentsOf: be16(1))
            p.append(contentsOf: be16(1))
            p.append(contentsOf: be32(ttl))
            p.append(contentsOf: be16(4))
            p.append(contentsOf: [192, 0, 2, 1])
        }
        if let soa {
            // MNAME and RNAME both point at the question name.
            var rdata: [UInt8] = [0xc0, 0x0c, 0xc0, 0x0c]
            for field in [2024010101, 7200, 3600, 1209600, soa.minimum] as [UInt32] {
                rdata.append(contentsOf: be32(field))
            }
            p.append(contentsOf: [0xc0, 0x0c])
            p.append(contentsOf: be16(6))
            p.append(contentsOf: be16(1))
            p.append(contentsOf: be32(soa.ttl))
            p.append(contentsOf: be16(UInt16(rdata.count)))
            p.append(contentsOf: rdata)
        }
        if let opt { p += optRecord(opt) }
        return Data(p)
    }

    private let t0 = Date(timeIntervalSince1970: 3_000_000)

    // MARK: - Lifetimes

    func testAnAnswerWithTtlZeroIsNotCached() {
        let cache = DnsResponseCache()
        let q = query("zero.example.com")
        cache.store(query: q, response: reply(to: q, answerTTLs: [0]), now: t0)
        XCTAssertNil(cache.lookup(query: q, now: t0))
        XCTAssertEqual(cache.count, 0)
    }

    func testAPositiveAnswerKeepsItsSmallestTtlUpToAnHour() {
        let cache = DnsResponseCache()
        let q = query("a.example.com")
        cache.store(query: q, response: reply(to: q, answerTTLs: [300, 42]), now: t0)
        XCTAssertNotNil(cache.lookup(query: q, now: t0.addingTimeInterval(41)))
        XCTAssertNil(cache.lookup(query: q, now: t0.addingTimeInterval(43)))

        let long = query("long.example.com")
        cache.store(query: long, response: reply(to: long, answerTTLs: [86_400]), now: t0)
        XCTAssertNotNil(cache.lookup(query: long, now: t0.addingTimeInterval(DnsResponseCache.maxPositiveTtl - 1)))
        XCTAssertNil(cache.lookup(query: long, now: t0.addingTimeInterval(DnsResponseCache.maxPositiveTtl + 1)))
    }

    func testATtlWithTheTopBitSetCountsAsZero() {
        let cache = DnsResponseCache()
        let q = query("huge.example.com")
        cache.store(query: q, response: reply(to: q, answerTTLs: [0x8000_0010]), now: t0)
        XCTAssertNil(cache.lookup(query: q, now: t0))
    }

    func testANoDataAnswerUsesTheSoaMinimum() {
        let cache = DnsResponseCache()
        let q = query("nodata.example.com", qtype: 28)
        let r = reply(to: q, soa: (ttl: 3600, minimum: 60))
        XCTAssertEqual(DnsResponseCache.negativeTTL(from: r), 60)
        cache.store(query: q, response: r, now: t0)
        XCTAssertNotNil(cache.lookup(query: q, now: t0.addingTimeInterval(59)))
        XCTAssertNil(cache.lookup(query: q, now: t0.addingTimeInterval(61)), "NODATA must not fall back to a 300 s default")
    }

    func testAnNxdomainUsesTheSmallerOfTheSoaTtlAndMinimum() {
        let cache = DnsResponseCache()
        let q = query("missing.example.com")
        let r = reply(to: q, rcode: 3, soa: (ttl: 30, minimum: 900))
        XCTAssertEqual(DnsResponseCache.negativeTTL(from: r), 30)
        cache.store(query: q, response: r, now: t0)
        XCTAssertNotNil(cache.lookup(query: q, now: t0.addingTimeInterval(29)))
        XCTAssertNil(cache.lookup(query: q, now: t0.addingTimeInterval(31)))
    }

    func testNegativeAnswersAreCappedAndKeptOnlyBrieflyWithoutAnSoa() {
        let cache = DnsResponseCache()
        let capped = query("capped.example.com")
        cache.store(query: capped, response: reply(to: capped, rcode: 3, soa: (ttl: 86_400, minimum: 86_400)), now: t0)
        XCTAssertNotNil(cache.lookup(query: capped, now: t0.addingTimeInterval(DnsResponseCache.maxNegativeTtl - 1)))
        XCTAssertNil(cache.lookup(query: capped, now: t0.addingTimeInterval(DnsResponseCache.maxNegativeTtl + 1)))

        let bare = query("bare.example.com", qtype: 28)
        cache.store(query: bare, response: reply(to: bare), now: t0)
        XCTAssertNotNil(cache.lookup(query: bare, now: t0.addingTimeInterval(DnsResponseCache.negativeTtlWithoutSoa - 1)))
        XCTAssertNil(cache.lookup(query: bare, now: t0.addingTimeInterval(DnsResponseCache.negativeTtlWithoutSoa + 1)))
    }

    func testFailedAndTruncatedRepliesAreNotCached() {
        let cache = DnsResponseCache()
        let q = query("bad.example.com")
        cache.store(query: q, response: reply(to: q, rcode: 2), now: t0)
        cache.store(query: q, response: reply(to: q, rcode: 5), now: t0)
        cache.store(query: q, response: reply(to: q, answerTTLs: [600], truncatedFlag: true), now: t0)
        XCTAssertEqual(cache.count, 0)
    }

    // MARK: - Key

    func testTheKeyIgnoresTxidCaseAndUdpSizeButNotDnssecFlagsOrOptions() {
        let plain = query("Mixed.Example.com", txid: 1, edns: EdnsSpec(udpSize: 1232))
        XCTAssertEqual(
            DnsResponseCache.cacheKey(from: plain),
            DnsResponseCache.cacheKey(from: query("mixed.example.COM", txid: 2, edns: EdnsSpec(udpSize: 4096))),
            "txid, letter case and UDP size do not change the answer"
        )
        let variants: [(String, Data)] = [
            ("DO", query("mixed.example.com", edns: EdnsSpec(dnssecOK: true))),
            ("CD", query("mixed.example.com", cd: true, edns: EdnsSpec())),
            ("AD", query("mixed.example.com", ad: true, edns: EdnsSpec())),
            ("no RD", query("mixed.example.com", rd: false, edns: EdnsSpec())),
            ("no EDNS", query("mixed.example.com")),
            ("client subnet", query("mixed.example.com", edns: EdnsSpec(options: [0x00, 0x08, 0x00, 0x04, 0x00, 0x01, 24, 0]))),
        ]
        let plainKey = DnsResponseCache.cacheKey(from: plain)
        for (label, variant) in variants {
            XCTAssertNotEqual(DnsResponseCache.cacheKey(from: variant), plainKey, label)
        }
    }

    func testADnssecQueryNeverGetsAPlainCachedReply() {
        let cache = DnsResponseCache()
        let plain = query("signed.example.com", edns: EdnsSpec())
        cache.store(query: plain, response: reply(to: plain, answerTTLs: [600], opt: EdnsSpec()), now: t0)
        XCTAssertNotNil(cache.lookup(query: query("signed.example.com", txid: 9, edns: EdnsSpec(udpSize: 4096)), now: t0))
        XCTAssertNil(cache.lookup(query: query("signed.example.com", edns: EdnsSpec(dnssecOK: true)), now: t0))
        XCTAssertNil(cache.lookup(query: query("signed.example.com", cd: true, edns: EdnsSpec()), now: t0))
    }

    func testCoalescingKeepsQueriesWithDifferentFlagsApart() {
        let pending = DnsPendingQueries()
        let plain = query("join.example.com", edns: EdnsSpec())
        guard case .forward = pending.join(query: plain, onResolved: { _ in }) else {
            return XCTFail("the first asker forwards")
        }
        XCTAssertEqual(pending.join(query: query("join.example.com", txid: 7, edns: EdnsSpec(udpSize: 512)), onResolved: { _ in }), .joined)
        guard case .forward = pending.join(query: query("join.example.com", edns: EdnsSpec(dnssecOK: true)), onResolved: { _ in }) else {
            return XCTFail("a DO query must not wait on a plain forward")
        }
        XCTAssertEqual(pending.snapshot().questions, 2)
    }

    // MARK: - EDNS and UDP size

    func testEdnsIsReadFromTheAdditionalSection() {
        let q = query("e.example.com", edns: EdnsSpec(udpSize: 4096, dnssecOK: true, options: [0x00, 0x0a, 0x00, 0x00]))
        let edns = DnsResponseCache.edns(from: q)
        XCTAssertEqual(edns?.udpPayloadSize, 4096)
        XCTAssertEqual(edns?.dnssecOK, true)
        XCTAssertEqual(edns?.options, Data([0x00, 0x0a, 0x00, 0x00]))
        XCTAssertNil(DnsResponseCache.edns(from: query("e.example.com")))

        XCTAssertEqual(DnsResponseCache.udpPayloadLimit(forQuery: query("e.example.com")), 512)
        XCTAssertEqual(DnsResponseCache.udpPayloadLimit(forQuery: query("e.example.com", edns: EdnsSpec(udpSize: 100))), 512)
        XCTAssertEqual(DnsResponseCache.udpPayloadLimit(forQuery: query("e.example.com", edns: EdnsSpec(udpSize: 1232))), 1232)
    }

    func testAReplyThatFitsIsSentUnchanged() {
        let q = query("fits.example.com", edns: EdnsSpec(udpSize: 1232))
        let r = reply(to: q, answerTTLs: Array(repeating: 60, count: 40), opt: EdnsSpec())
        XCTAssertGreaterThan(r.count, 512)
        XCTAssertLessThanOrEqual(r.count, 1232)
        let fitted = DnsResponseCache.fittedForUdp(r, query: q)
        XCTAssertFalse(fitted.truncated)
        XCTAssertEqual(fitted.reply, r)
    }

    func testAReplyOverTheClientsLimitIsTruncatedWithTcSet() {
        let q = query("big.example.com", txid: 0xbeef)
        let r = reply(to: q, answerTTLs: Array(repeating: 60, count: 40), opt: EdnsSpec())
        XCTAssertGreaterThan(r.count, 512)

        let fitted = DnsResponseCache.fittedForUdp(r, query: q)
        XCTAssertTrue(fitted.truncated)
        let out = fitted.reply
        XCTAssertLessThanOrEqual(out.count, 512)
        XCTAssertEqual(Array(out[0..<2]), [0xbe, 0xef], "transaction ID kept")
        XCTAssertEqual(out[2] & 0x02, 0x02, "TC set")
        XCTAssertEqual(out[3] & 0x0f, 0, "RCODE kept")
        XCTAssertEqual(Array(out[4..<10]), [0, 1, 0, 0, 0, 0], "question only, no answers or authority")
        XCTAssertEqual(DnsResponseCache.questionKey(from: out), DnsResponseCache.questionKey(from: q))
        XCTAssertEqual(out[11], 1, "the reply's OPT record is kept when it fits")
        XCTAssertNotNil(DnsResponseCache.edns(from: out))
    }

    func testAnUnreadableOversizedReplyBecomesAnEmptyTruncatedAnswer() {
        let q = query("odd.example.com")
        var junk = Data([0x12, 0x34, 0x81, 0x80, 0x00, 0x01, 0, 0, 0, 0, 0, 0, 0x7f])
        junk.append(Data(repeating: 0x41, count: 600))
        let fitted = DnsResponseCache.fittedForUdp(junk, query: q)
        XCTAssertTrue(fitted.truncated)
        XCTAssertLessThanOrEqual(fitted.reply.count, 512)
        XCTAssertEqual(fitted.reply[2] & 0x02, 0x02)
        XCTAssertEqual(DnsResponseCache.questionKey(from: fitted.reply), DnsResponseCache.questionKey(from: q))
    }
}
