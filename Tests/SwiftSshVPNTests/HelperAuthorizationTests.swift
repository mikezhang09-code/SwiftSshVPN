import XCTest
import Darwin
import HelperAuthorization

final class HelperAuthorizationTests: XCTestCase {
    func testMissingRecordDeniesEveryone() {
        let decision = HelperAuthorization.decide(peerUid: 501, peerCdhash: "ab", record: nil)
        XCTAssertFalse(decision.isAuthorized)
    }

    func testAuthorizedUserAndCodeAllowed() {
        let record = AuthorizedClientRecord(uid: 501, cdhash: "ABCDEF")
        XCTAssertEqual(HelperAuthorization.decide(peerUid: 501, peerCdhash: "abcdef", record: record), .authorized)
    }

    func testDifferentUidRejected() {
        let record = AuthorizedClientRecord(uid: 501, cdhash: "abcdef")
        XCTAssertFalse(HelperAuthorization.decide(peerUid: 502, peerCdhash: "abcdef", record: record).isAuthorized)
        XCTAssertFalse(HelperAuthorization.decide(peerUid: 0, peerCdhash: "abcdef", record: record).isAuthorized)
    }

    func testDifferentOrUnknownCodeRejected() {
        let record = AuthorizedClientRecord(uid: 501, cdhash: "abcdef")
        XCTAssertFalse(HelperAuthorization.decide(peerUid: 501, peerCdhash: "123456", record: record).isAuthorized)
        XCTAssertFalse(HelperAuthorization.decide(peerUid: 501, peerCdhash: nil, record: record).isAuthorized)
    }

    func testUidOnlyRecordWhenAppUnsigned() {
        let record = AuthorizedClientRecord(uid: 501, cdhash: "")
        XCTAssertEqual(HelperAuthorization.decide(peerUid: 501, peerCdhash: nil, record: record), .authorized)
        XCTAssertFalse(HelperAuthorization.decide(peerUid: 502, peerCdhash: nil, record: record).isAuthorized)
    }

    func testRecordRoundTripAndMalformedInput() throws {
        let record = AuthorizedClientRecord(uid: 501, cdhash: "DEADBEEF")
        let decoded = HelperAuthorization.decode(try HelperAuthorization.encode(record))
        XCTAssertEqual(decoded, AuthorizedClientRecord(uid: 501, cdhash: "deadbeef"))
        XCTAssertNil(HelperAuthorization.decode(Data("not json".utf8)))
        XCTAssertNil(HelperAuthorization.decode(Data("{\"uid\":\"x\"}".utf8)))
    }

    /// The daemon identifies peers by audit token; the app records its own cdhash at install.
    /// Both paths must agree for the same process or the helper would reject the real app.
    func testAuditTokenCdhashMatchesSelfCdhash() throws {
        guard let selfHash = HelperAuthorization.selfCdhash() else {
            throw XCTSkip("test host is not code-signed")
        }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        XCTAssertEqual(kr, KERN_SUCCESS)
        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        XCTAssertEqual(HelperAuthorization.cdhash(forAuditToken: tokenData), selfHash)
    }
}
