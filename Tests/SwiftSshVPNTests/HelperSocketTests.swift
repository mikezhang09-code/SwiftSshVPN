import XCTest
import Darwin
@testable import SwiftSshVPN
import HelperAuthorization

final class HelperSocketTests: XCTestCase {
    /// Returns a connected `AF_UNIX` pair; `.client` stands in for the peer, `.server` for the
    /// descriptor the daemon would have accepted.
    private func makePair() throws -> (server: Int32, client: Int32) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw XCTSkip("socketpair unavailable in this environment")
        }
        // A write whose peer has closed must fail with EPIPE rather than raising SIGPIPE, which
        // would terminate the whole test process.
        var noSigPipe: Int32 = 1
        for fd in fds {
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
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

        // Reassembly needs the second write to land after the first read returns, so this is the
        // one case that needs a second thread. Join it before returning, or teardown closes the
        // descriptors out from under a writer that is still running.
        let writerFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            self.send("{\"cmd\":", to: pair.client)
            usleep(120_000)
            self.send("\"poll\"}\n", to: pair.client)
            writerFinished.signal()
        }
        let got = HelperSocket.readRequestLine(fd: pair.server, deadline: Date().addingTimeInterval(3))
        XCTAssertEqual(writerFinished.wait(timeout: .now() + 5), .success, "writer must finish before teardown")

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

        // Buffer more than the ceiling with no newline in it. Done on this thread so no writer
        // can outlive the test, and non-blocking so a full socket buffer cannot wedge it.
        _ = fcntl(pair.client, F_SETFL, fcntl(pair.client, F_GETFL) | O_NONBLOCK)
        let chunk = [UInt8](repeating: 0x41, count: 4096)
        var buffered = 0
        for _ in 0..<16 {
            let n = chunk.withUnsafeBytes { Darwin.write(pair.client, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            buffered += n
        }
        XCTAssertGreaterThan(buffered, 1024, "test requires more than the ceiling to be buffered")

        let got = HelperSocket.readRequestLine(
            fd: pair.server,
            maxBytes: 1024,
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

    /// Regression test for the crash class that killed the test process and the app: a write to a
    /// socket whose peer has closed must fail with `EPIPE` rather than raising `SIGPIPE`.
    func testWriteToClosedPeerFailsWithoutRaisingSignal() throws {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw XCTSkip("socketpair unavailable in this environment")
        }
        defer { close(fds[0]) }
        HelperSocket.applyIoTimeouts(fd: fds[0], seconds: 1.0)
        close(fds[1])

        // Reaching the assertions below at all is the real proof: an unhandled SIGPIPE would
        // terminate the process here instead.
        HelperSocket.writeResponseLine(fd: fds[0], payload: Data("{\"ok\":true}".utf8))

        let bytes = [UInt8](repeating: 0x41, count: 16)
        let n = bytes.withUnsafeBytes { Darwin.write(fds[0], $0.baseAddress, $0.count) }
        XCTAssertEqual(n, -1)
        XCTAssertEqual(errno, EPIPE)
    }

    /// Regression test: Full VPN `start` with China IPv4 bypass enabled sends ~5,500 CIDRs
    /// (~105 KB of JSON), which must fit comfortably under `HelperSocket.maxRequestBytes`.
    func testLargeStartPayloadWithBypassCidrsIsAccepted() throws {
        let pair = try makePair()
        HelperSocket.applyIoTimeouts(fd: pair.server, seconds: 1.0)
        HelperSocket.applyIoTimeouts(fd: pair.client, seconds: 2.0)

        let payload = String(repeating: "\"1.0.0.0/24\",", count: 8000)
        let request = "{\"cmd\":\"start\",\"bypassCidrs\":[\(payload)\"10.0.0.0/8\"]}\n"
        let bytes = Array(request.utf8)
        XCTAssertGreaterThan(bytes.count, 100_000)

        let writerFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            var sent = 0
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                while sent < bytes.count {
                    let w = Darwin.write(pair.client, base.advanced(by: sent), bytes.count - sent)
                    if w > 0 { sent += w }
                    else if errno == EINTR { continue }
                    else { break }
                }
            }
            writerFinished.signal()
        }

        let got = HelperSocket.readRequestLine(fd: pair.server, deadline: Date().addingTimeInterval(3))
        XCTAssertEqual(writerFinished.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(got?.count, bytes.count - 1)
    }

    func testConcurrencyBoundIsPositiveAndFinite() {
        XCTAssertGreaterThan(HelperSocket.maxConcurrentClients, 0)
        XCTAssertLessThanOrEqual(HelperSocket.maxConcurrentClients, 64)
        XCTAssertGreaterThan(HelperSocket.requestDeadlineSeconds, HelperSocket.ioTimeoutSeconds)
        XCTAssertGreaterThanOrEqual(HelperSocket.maxRequestBytes, 1_048_576)
    }

    func testTunnelHelperClientCommandTimeouts() {
        XCTAssertEqual(TunnelHelperClient.defaultTimeoutSeconds(forCommand: "start"), 12.0)
        XCTAssertEqual(TunnelHelperClient.defaultTimeoutSeconds(forCommand: "stop"), 8.0)
        XCTAssertEqual(TunnelHelperClient.defaultTimeoutSeconds(forCommand: "killswitch"), 8.0)
        XCTAssertEqual(TunnelHelperClient.defaultTimeoutSeconds(forCommand: "poll"), 4.0)
        XCTAssertGreaterThan(TunnelHelperClient.defaultTimeoutSeconds(forCommand: "move_vps"), HelperSocket.vpsMoveWaitSeconds,
                             "the app must outwait the daemon, or it never hears why a move failed")
        XCTAssertEqual(TunnelHelperClient.defaultTimeoutSeconds(forCommand: "info"), 4.0)
    }

    func testSendSocketRequestDistinguishesTimeoutFromServerClose() throws {
        let sockPath = NSTemporaryDirectory() + "swiftsshvpn-test-\(UUID().uuidString).sock"
        defer { unlink(sockPath) }

        let listenFd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFd, 0)
        defer { Darwin.close(listenFd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = sockPath.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
                strncpy(dst, cstr, maxLen - 1)
            }
        }
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)
        XCTAssertEqual(Darwin.listen(listenFd, 4), 0)

        let ready = DispatchSemaphore(value: 0)
        let releaseStalledClient = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            // Connection 1: accept and stall past client timeout without writing/closing.
            let stalledFd = Darwin.accept(listenFd, nil, nil)
            ready.signal()
            _ = releaseStalledClient.wait(timeout: .now() + 5.0)
            if stalledFd >= 0 { Darwin.close(stalledFd) }

            // Connection 2: accept, consume the request line, then close without writing a response.
            let closedFd = Darwin.accept(listenFd, nil, nil)
            if closedFd >= 0 {
                HelperSocket.applyIoTimeouts(fd: closedFd, seconds: 1.0)
                _ = HelperSocket.readRequestLine(fd: closedFd, deadline: Date().addingTimeInterval(2.0))
                Darwin.close(closedFd)
            }
        }

        XCTAssertThrowsError(
            try TunnelHelperClient.sendSocketRequest(
                HelperControlRequest(cmd: "start"),
                socketPath: sockPath,
                timeoutSeconds: 0.2
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("timed out"), "Unexpected timeout message: \(error.localizedDescription)")
            XCTAssertFalse(error.localizedDescription.contains("closed the connection"))
        }
        _ = ready.wait(timeout: .now() + 1.0)
        releaseStalledClient.signal()

        XCTAssertThrowsError(
            try TunnelHelperClient.sendSocketRequest(
                HelperControlRequest(cmd: "start"),
                socketPath: sockPath,
                timeoutSeconds: 1.0
            )
        ) { error in
            XCTAssertEqual(error.localizedDescription, "Helper daemon closed the connection without a response")
        }
    }
}
