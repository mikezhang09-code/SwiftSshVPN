import XCTest
import Darwin
@testable import SwiftSshVPN

/// Plan N8 (Sprint 11): bounded udpgw queue, and oversized datagrams detected instead of cut.
final class UdpLimitsTests: XCTestCase {
    func testUdpgwQueueAdmitsFramesUpToItsLimit() {
        let limit = UdpgwRelayClient.maxQueuedFrameBytes
        XCTAssertEqual(limit, 1 << 20)
        XCTAssertTrue(UdpgwRelayClient.admitsFrame(frameBytes: 1_500, queuedBytes: 0))
        XCTAssertTrue(UdpgwRelayClient.admitsFrame(frameBytes: 1_500, queuedBytes: limit - 1_500))
        XCTAssertFalse(UdpgwRelayClient.admitsFrame(frameBytes: 1_500, queuedBytes: limit - 1_499),
                       "a frame that would pass the limit is dropped, as UDP may be")
        XCTAssertFalse(UdpgwRelayClient.admitsFrame(frameBytes: 1, queuedBytes: limit))
    }

    func testMetricsCountQueueDropsAndTruncatedDatagrams() {
        let metrics = RuntimeMetricsCollector()
        metrics.recordUdpRelayQueueDrop()
        metrics.recordUdpRelayQueueDrop()
        metrics.recordUdpTruncatedDatagram()
        var snap = metrics.buildSnapshot(bytesSent: 0, bytesReceived: 0, workers: [])
        XCTAssertEqual(snap.udpRelayQueueDrops, 2)
        XCTAssertEqual(snap.udpTruncatedDatagrams, 1)
        metrics.reset()
        snap = metrics.buildSnapshot(bytesSent: 0, bytesReceived: 0, workers: [])
        XCTAssertEqual(snap.udpRelayQueueDrops, 0)
        XCTAssertEqual(snap.udpTruncatedDatagrams, 0)
    }

    /// Round 9 found a peak of 562 associations but not when it happened.
    func testAssociationPeakRecordsWhenAndUnderWhichState() {
        let metrics = RuntimeMetricsCollector()
        let step = RuntimeMetricsCollector.udpAssociationsPeakLogStep
        var logged: [Int] = []
        let first = Date(timeIntervalSince1970: 1_000)
        for i in 0..<(step * 2) {
            if let peak = metrics.recordUdpAssociationOpened(whileBlocked: i >= step, now: first.addingTimeInterval(Double(i))) {
                logged.append(peak)
            }
        }
        XCTAssertEqual(logged, [step, step * 2], "one log line per step, not per association")
        var snap = metrics.buildSnapshot(bytesSent: 0, bytesReceived: 0, workers: [])
        XCTAssertEqual(snap.udpAssociationsPeak, step * 2)
        XCTAssertEqual(snap.udpAssociationsPeakAt, first.addingTimeInterval(Double(step * 2 - 1)))
        XCTAssertTrue(snap.udpAssociationsPeakWhileBlocked)

        metrics.recordUdpAssociationClosed()
        XCTAssertNil(metrics.recordUdpAssociationOpened(whileBlocked: false), "back to the peak, not above it")
        snap = metrics.buildSnapshot(bytesSent: 0, bytesReceived: 0, workers: [])
        XCTAssertTrue(snap.udpAssociationsPeakWhileBlocked, "the earlier peak is kept")

        metrics.reset()
        snap = metrics.buildSnapshot(bytesSent: 0, bytesReceived: 0, workers: [])
        XCTAssertNil(snap.udpAssociationsPeakAt)
    }

    func testReceiveDatagramReportsTruncationAndTheSender() throws {
        let receiver = try boundUdpSocket()
        defer { Darwin.close(receiver.fd) }
        let sender = try boundUdpSocket()
        defer { Darwin.close(sender.fd) }

        send(from: sender.fd, to: receiver.port, bytes: 5_000)
        send(from: sender.fd, to: receiver.port, bytes: 100)

        var small = [UInt8](repeating: 0, count: 4_096)
        let big = try XCTUnwrap(waitForDatagram(fd: receiver.fd, buffer: &small))
        XCTAssertTrue(big.truncated, "a 5,000-byte datagram does not fit a 4,096-byte buffer")

        var buffer = [UInt8](repeating: 0, count: Socks5Server.udpReceiveBufferSize)
        let ok = try XCTUnwrap(waitForDatagram(fd: receiver.fd, buffer: &buffer))
        XCTAssertFalse(ok.truncated)
        XCTAssertEqual(ok.length, 100)
        var from = ok.addr
        let fromPort = withUnsafePointer(to: &from) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
        }
        XCTAssertEqual(fromPort, sender.port, "the sender's address comes back for the reply")
        XCTAssertGreaterThanOrEqual(Socks5Server.udpReceiveBufferSize, 65_507, "fits the largest IPv4 UDP payload")
    }

    // MARK: - Helpers

    private func boundUdpSocket() throws -> (fd: Int32, port: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw NSError(domain: "UdpLimitsTests", code: 1) }
        var size: Int32 = 65_536
        Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "UdpLimitsTests", code: 2)
        }
        _ = Darwin.fcntl(fd, F_SETFL, Darwin.fcntl(fd, F_GETFL) | O_NONBLOCK)
        var name = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        return (fd, UInt16(bigEndian: name.sin_port))
    }

    private func send(from fd: Int32, to port: UInt16, bytes: Int) {
        let payload = [UInt8](repeating: 0x5a, count: bytes)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        let sent = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.sendto(fd, payload, payload.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(sent, bytes)
    }

    private func waitForDatagram(
        fd: Int32,
        buffer: inout [UInt8]
    ) -> (length: Int, addr: sockaddr_storage, addrLen: socklen_t, truncated: Bool)? {
        let end = Date().addingTimeInterval(2)
        while Date() < end {
            if let got = Socks5Server.receiveDatagram(fd: fd, into: &buffer) { return got }
            usleep(10_000)
        }
        return nil
    }
}
