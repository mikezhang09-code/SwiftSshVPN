import XCTest
import Darwin
@testable import SwiftSshVPN

/// Records what a `SocketSession` reports back.
private final class RecordingSessionDelegate: VpnSessionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var reasons: [String] = []
    let disconnected: XCTestExpectation

    init(disconnected: XCTestExpectation) {
        self.disconnected = disconnected
    }

    var disconnectReasons: [String] { lock.withLock { reasons } }

    func verifyHostKey(hostname: String, port: Int, fingerprint: String, mismatch: Bool) async -> Bool { false }
    func promptSecret(title: String, message: String) async -> String? { nil }
    func sessionConnected(session: SocketSession, remoteIP: String) async {}
    func sessionDisconnected(session: SocketSession, reason: String) async {
        lock.withLock { reasons.append(reason) }
        disconnected.fulfill()
    }
    func sessionLog(_ message: String) {}
}

final class CsshHandshakeDeadlineTests: XCTestCase {
    /// A TCP listener on 127.0.0.1 that never accepts: the kernel completes the TCP handshake
    /// from the backlog, and no SSH banner ever arrives, like a path that lets TCP through but
    /// not SSH.
    private func silentListener() throws -> (fd: Int32, port: Int) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "silentListener", code: 1) }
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
        guard bound == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "silentListener", code: 2)
        }
        var name = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        return (fd, Int(UInt16(bigEndian: name.sin_port)))
    }

    private func config(port: Int) -> SshTargetConfig {
        SshTargetConfig(
            hostname: "127.0.0.1",
            port: port,
            username: "nobody",
            authMode: .sshKey,
            password: "",
            privateKeyPath: "",
            keyPassphrase: ""
        )
    }

    func testSessionGivesUpWhenTheServerNeverSendsABanner() throws {
        let listener = try silentListener()
        defer { Darwin.close(listener.fd) }
        let gone = expectation(description: "session reported a disconnect")
        let delegate = RecordingSessionDelegate(disconnected: gone)
        let started = Date()
        let session = SocketSession(
            config: config(port: listener.port),
            knownHostsPath: NSTemporaryDirectory() + "cssh-deadline-known_hosts",
            delegate: delegate,
            handshakeDeadlineSeconds: 0.5
        )
        wait(for: [gone], timeout: 10)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertTrue(session.isClosed)
        XCTAssertGreaterThanOrEqual(elapsed, 0.4, "the session must not give up before its deadline")
        XCTAssertLessThan(elapsed, 5, "the session must give up soon after its deadline")
        let reasons = delegate.disconnectReasons
        XCTAssertEqual(reasons.count, 1, "exactly one disconnect is reported: \(reasons)")
        let reason = try XCTUnwrap(reasons.first)
        XCTAssertTrue(reason.contains("waiting for the SSH handshake"), reason)
        XCTAssertEqual(VPNManager.classifyLibsshFailure(reason: reason), .timedOut)
    }

    func testHandshakeTimeoutReasonIsNotMistakenForAnAuthenticationFailure() {
        let reason = SocketSession.handshakeTimeoutReason(hostname: "203.0.113.7", port: 22, seconds: 30)
        XCTAssertTrue(reason.contains("30 s"), reason)
        XCTAssertTrue(reason.contains("203.0.113.7:22"), reason)
        XCTAssertEqual(VPNManager.classifyLibsshFailure(reason: reason), .timedOut)
        XCTAssertGreaterThanOrEqual(SocketSession.defaultHandshakeDeadlineSeconds, 20,
                                    "slow networks need well over 10 s for TCP plus the handshake")
        XCTAssertLessThan(SocketSession.defaultHandshakeDeadlineSeconds, 60)
    }
}
