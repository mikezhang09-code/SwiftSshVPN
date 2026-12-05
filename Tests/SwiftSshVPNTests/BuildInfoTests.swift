import XCTest
@testable import SwiftSshVPN

final class BuildInfoTests: XCTestCase {
    func testCommitComesFromTheInfoPlistKey() {
        XCTAssertEqual(BuildInfo.commit(from: [BuildInfo.commitInfoKey: "da3ec38"]), "da3ec38")
        XCTAssertEqual(BuildInfo.commit(from: [BuildInfo.commitInfoKey: " da3ec38-modified\n"]), "da3ec38-modified")
        XCTAssertEqual(BuildInfo.commit(from: [BuildInfo.commitInfoKey: ""]), "unknown")
        XCTAssertEqual(BuildInfo.commit(from: ["CFBundleName": "SwiftSshVPN"]), "unknown")
        XCTAssertEqual(BuildInfo.commit(from: nil), "unknown")
    }

    func testDisconnectSnapshotsNameTheBuild() {
        let record = DisconnectLogRecorder.formatRecord(
            event: "worker_exit",
            reason: "worker :12345 exited (code 255)",
            profileName: "Tokyo",
            endpoint: "ubuntu@203.0.113.10:22",
            mode: "Full VPN (utun)",
            utunName: "utun8",
            bytesSent: 1,
            bytesReceived: 2,
            logs: [],
            build: "abc1234"
        )
        XCTAssertTrue(record.contains("| tx: 1 | rx: 2 | build: abc1234\n"), record)
    }

    func testSupportBundlesNameTheBuild() throws {
        let data = try SupportBundleExporter.exportJSON(
            profileName: "Tokyo",
            endpoint: "ubuntu@203.0.113.5:22",
            mode: "Full VPN",
            utunName: "utun9",
            snapshot: RuntimeMetricsCollector().buildSnapshot(bytesSent: 0, bytesReceived: 0, workers: []),
            events: [],
            logs: [],
            build: "abc1234"
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["build"] as? String, "abc1234")
        XCTAssertEqual((root["counters"] as? [String: Any])?["dnsTruncatedReplies"] as? Int, 0)
    }
}
