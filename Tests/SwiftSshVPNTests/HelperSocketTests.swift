import XCTest
import Darwin
import HelperAuthorization

final class HelperSocketTests: XCTestCase {
    /// Returns a connected `AF_UNIX` pair; `.client` stands in for the peer, `.server` for the
    /// descriptor the daemon would have accepted.
    private func makePair() throws -> (server: Int32, client: Int32) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw XCTSkip("socketpair unavailable in this environment")
        }
        addTeardownBlock {
            close(fds[0])
            close(fds[1])
        }
        return (server: fds[0], client: fds[1])
    }

    private func send(_ text: String, to fd: Int32) {
        let bytes = Array(text.utf8)
        let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        XCTAssertEqual(written, bytes.count)
    }

    func testReadsNewlineTerminatedRequest() throws {
        let pair = try makePair()
        XCTAssertTrue(HelperSocket.applyIoTimeouts(fd: pair.server, seconds: 1.0))

        send("{\"cmd\":\"info\"}\n", to: pair.client)
        let got = HelperSocket.readRequestLine(fd: pair.server, deadline: Date().addingTimeInterval(2))

        XCTAssertEqual(got.flatMap { String(data: $0, encoding: .utf8) }, "{\"cmd\":\"info\"}")
    }

    func testTrailingBytesAfterNewlineAreNotConsumedIntoTheRequest() throws {
        let pair = try makePair()
        HelperSocket.applyIoTimeouts(fd: pair.server, seconds: 1.0)

        send("{\"cmd\":\"stop\"}\n{\"cmd\":\"start\"}\n", to: pair.client)
        let got = HelperSocket.readRequestLine(fd: pair.server, deadline: Date().addingTimeInterval(2))

        XCTAssertEqual(got.flatMap { String(data: $0, encoding: .utf8) }, "{\"cmd\":\"stop\"}")
    }

    func testReassemblesRequestSplitAcrossWrites() throws {
        let pair = try makePair()
        HelperSocket.applyIoTimeouts(fd: pair.server, seconds: 1.0)

        DispatchQueue.global().async {
            self.send("{\"cmd\":", to: pair.client)
            usleep(120_000)
            self.send("\"poll\"}\n", to: pair.client)
        }
        let got = HelperSocket.readRequestLine(fd: pair.server, deadline: Date().addingTimeInterval(3))

        XCTAssertEqual(got.flatMap { String(data: $0, encoding: .utf8) }, "{\"cmd\":\"poll\"}")
    }

    /// Regression test for the handler-thread exhaustion path: a peer that connects and sends
    /// nothing must be dropped at the deadline rather than blocking in `read` indefinitely.
    func testSilentPeerIsDroppedAtDeadlineInsteadOfBlocking() throws {
        let pair = try makePair()
        XCTAssertTrue(HelperSocket.applyIoTimeouts(fd: pair.server, seconds: 0.2))

        let started = Date()
        let got = HelperSocket.readRequestLine(fd: pair.server, deadline: started.addingTimeInterval(0.4))
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertNil(got, "a peer that sends nothing must not produce a request")
        XCTAssertLessThan(elapsed, 5.0, "read must be bounded by the deadline, not block forever")
    }

    /// A peer that sends one byte and then stalls must also be bounded — this is the shape that
    /// defeated the previous implementation, whose deadline was only checked between reads.
    func testPartialRequestThenSilenceIsBounded() throws {
        let pair = try makePair()
        HelperSocket.applyIoTimeouts(fd: pair.server, seconds: 0.2)
        send("{", to: pair.client)

        let started = Date()
        let got = HelperSocket.readRequestLine(fd: pair.server, deadline: started.addingTimeInterval(0.4))

        XCTAssertNil(got)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5.0)
    }

    func testPeerCloseWithoutNewlineYieldsBufferedPayload() throws {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw XCTSkip("socketpair unavailable in this environment")
        }
        defer { close(fds[0]) }
        HelperSocket.applyIoTimeouts(fd: fds[0], seconds: 1.0)

        send("{\"cmd\":\"info\"}", to: fds[1])
        close(fds[1])

        let got = HelperSocket.readRequestLine(fd: fds[0], deadline: Date().addingTimeInterval(2))
        XCTAssertEqual(got.flatMap { String(data: $0, encoding: .utf8) }, "{\"cmd\":\"info\"}")
    }

    func testImmediatePeerCloseYieldsNothing() throws {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw XCTSkip("socketpair unavailable in this environment")
        }
        defer { close(fds[0]) }
        HelperSocket.applyIoTimeouts(fd: fds[0], seconds: 1.0)
        close(fds[1])

        XCTAssertNil(HelperSocket.readRequestLine(fd: fds[0], deadline: Date().addingTimeInterval(2)))
    }

    func testOversizedRequestWithoutNewlineIsRejected() throws {
        let pair = try makePair()
        HelperSocket.applyIoTimeouts(fd: pair.server, seconds: 1.0)

        let blob = String(repeating: "A", count: 4096)
        DispatchQueue.global().async {
            for _ in 0..<64 {
                let bytes = Array(blob.utf8)
                _ = bytes.withUnsafeBytes { Darwin.write(pair.client, $0.baseAddress, $0.count) }
            }
        }

        let got = HelperSocket.readRequestLine(
            fd: pair.server,
            maxBytes: 8192,
            deadline: Date().addingTimeInterval(3)
        )
        XCTAssertNil(got, "a peer streaming past the byte ceiling without a newline must be rejected")
    }

    func testWriteResponseLineAppendsSingleNewline() throws {
        let pair = try makePair()
        HelperSocket.applyIoTimeouts(fd: pair.client, seconds: 1.0)

        HelperSocket.writeResponseLine(fd: pair.server, payload: Data("{\"ok\":true}".utf8))

        var buf = [UInt8](repeating: 0, count: 64)
        let n = buf.withUnsafeMutableBytes { Darwin.read(pair.client, $0.baseAddress, $0.count) }
        XCTAssertGreaterThan(n, 0)
        XCTAssertEqual(String(decoding: buf[..<max(0, n)], as: UTF8.self), "{\"ok\":true}\n")
    }

    func testConcurrencyBoundIsPositiveAndFinite() {
        XCTAssertGreaterThan(HelperSocket.maxConcurrentClients, 0)
        XCTAssertLessThanOrEqual(HelperSocket.maxConcurrentClients, 64)
        XCTAssertGreaterThan(HelperSocket.requestDeadlineSeconds, HelperSocket.ioTimeoutSeconds)
    }
}
