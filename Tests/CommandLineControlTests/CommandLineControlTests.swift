import CommandLineControl
import Foundation
import XCTest

final class ControlArgumentsTests: XCTestCase {
    private func parse(_ words: String...) throws -> ControlInvocation {
        try ControlArguments.parse(words, currentDirectory: "/Users/me/work")
    }

    func testExportAndImport() throws {
        XCTAssertEqual(try parse("export", "vps.json").request,
                       ControlRequest(command: .exportProfiles, paths: ["/Users/me/work/vps.json"]))
        XCTAssertEqual(try parse("export", "~/x.json", "a1-ubuntu", "e2-ubuntu").request?.names, ["a1-ubuntu", "e2-ubuntu"])
        XCTAssertEqual(try parse("import", "vps.json").request,
                       ControlRequest(command: .importProfiles, paths: ["/Users/me/work/vps.json"], existing: .skip))
        XCTAssertEqual(try parse("import", "vps.json", "--existing", "replace").request?.existing, .replace)
        XCTAssertThrowsError(try parse("export"))
        XCTAssertThrowsError(try parse("import"))
        XCTAssertThrowsError(try parse("import", "a.json", "b.json"))
        XCTAssertThrowsError(try parse("import", "a.json", "--existing", "merge"))
        XCTAssertThrowsError(try parse("export", "a.json", "--force"))
    }

    func testConnectWithAWait() throws {
        let invocation = try parse("connect", "a1-ubuntu", "--wait", "60")
        XCTAssertEqual(invocation.request, ControlRequest(command: .connect, profile: "a1-ubuntu"))
        XCTAssertEqual(invocation.wait, .connected(profile: "a1-ubuntu"))
        XCTAssertEqual(invocation.waitSeconds, 60)
        XCTAssertFalse(invocation.json)
    }

    func testConnectWithoutAWaitOnlyAsks() throws {
        let invocation = try parse("--json", "connect", "GCP east")
        XCTAssertEqual(invocation.request?.profile, "GCP east")
        XCTAssertNil(invocation.wait)
        XCTAssertTrue(invocation.json)
    }

    func testWrongArgumentsAreRefused() {
        XCTAssertThrowsError(try parse("connect"))
        XCTAssertThrowsError(try parse("connect", "a", "b"))
        XCTAssertThrowsError(try parse("connect", "a", "--wait"))
        XCTAssertThrowsError(try parse("connect", "a", "--wait", "soon"))
        XCTAssertThrowsError(try parse("status", "now"))
        XCTAssertThrowsError(try parse("log", "-3"))
        XCTAssertThrowsError(try parse("upload", "x"))
        XCTAssertThrowsError(try parse("upload", "--to", "in"))
        XCTAssertThrowsError(try parse("upload", "x", "--to", "in", "--existing", "merge"))
        XCTAssertThrowsError(try parse("upload", "x", "--to", "in", "--fast"))
        XCTAssertThrowsError(try parse("wait", "forever"))
        XCTAssertThrowsError(try parse("reboot"))
        XCTAssertThrowsError(try parse())
    }

    func testHelpIsAnEmptyUsageError() {
        XCTAssertThrowsError(try parse("help")) { error in
            XCTAssertEqual(error as? ControlUsageError, ControlUsageError(""))
        }
    }

    func testUploadPathsAreMadeAbsoluteOnTheMacAndHomeRelativeOnTheVps() throws {
        let invocation = try parse("upload", "files", "/tmp/a.bin", "--to", "~/in", "--existing", "replace", "--wait", "600")
        XCTAssertEqual(invocation.request, ControlRequest(
            command: .upload,
            paths: ["/Users/me/work/files", "/tmp/a.bin"],
            destination: "in",
            existing: .replace
        ))
        XCTAssertEqual(invocation.wait, .transferEnded)
    }

    func testDownloadPathsGoTheOtherWay() throws {
        let invocation = try parse("download", "~/in/files", "--to", "back", "--profile", "e2-ubuntu")
        XCTAssertEqual(invocation.request, ControlRequest(
            command: .download,
            profile: "e2-ubuntu",
            paths: ["in/files"],
            destination: "/Users/me/work/back",
            existing: .skip
        ))
        XCTAssertNil(invocation.wait)
    }

    func testBundleAndLog() throws {
        XCTAssertEqual(try parse("bundle", "../b.json").request, ControlRequest(command: .bundle, paths: ["/Users/me/b.json"]))
        XCTAssertEqual(try parse("log").request?.count, 50)
        XCTAssertEqual(try parse("log", "200").request?.count, 200)
    }

    func testWaitOnlyAsksForTheStatus() throws {
        let invocation = try parse("wait", "connected", "--profile", "e2-ubuntu", "--timeout", "90")
        XCTAssertNil(invocation.request)
        XCTAssertEqual(invocation.wait, .connected(profile: "e2-ubuntu"))
        XCTAssertEqual(invocation.waitSeconds, 90)
        XCTAssertEqual(try parse("wait", "disconnected").waitSeconds, 60)
    }

    func testRemotePaths() {
        XCTAssertEqual(ControlArguments.remote("~"), ".")
        XCTAssertEqual(ControlArguments.remote("~/a/b"), "a/b")
        XCTAssertEqual(ControlArguments.remote("/srv/x"), "/srv/x")
        XCTAssertEqual(ControlArguments.remote("a"), "a")
    }
}

final class ControlWaitTests: XCTestCase {
    private func status(_ state: String, profile: String? = nil, transfer: ControlTransfer? = nil) -> ControlStatus {
        ControlStatus(state: state, detail: state, profile: profile, build: "test", transfer: transfer)
    }

    func testConnectedToTheNamedProfile() {
        let target = ControlWaitTarget.connected(profile: "e2-ubuntu")
        XCTAssertEqual(ControlWait.outcome(target, status("connecting", profile: "e2-ubuntu")), .keepWaiting)
        XCTAssertEqual(ControlWait.outcome(target, status("connected", profile: "a1-ubuntu")), .keepWaiting)
        XCTAssertEqual(ControlWait.outcome(target, status("connected", profile: "E2-Ubuntu")), .reached)
        XCTAssertEqual(ControlWait.outcome(.connected(profile: nil), status("connected", profile: "a1-ubuntu")), .reached)
        XCTAssertEqual(ControlWait.outcome(target, status("error")), .failed("error"))
    }

    func testDisconnected() {
        XCTAssertEqual(ControlWait.outcome(.disconnected, status("connected")), .keepWaiting)
        XCTAssertEqual(ControlWait.outcome(.disconnected, status("disconnected")), .reached)
        XCTAssertEqual(ControlWait.outcome(.disconnected, status("error")), .reached)
    }

    func testTransfer() {
        func outcome(_ transfer: ControlTransfer?) -> ControlWaitOutcome {
            ControlWait.outcome(.transferEnded, status("connected", transfer: transfer))
        }
        XCTAssertEqual(outcome(nil), .reached)
        XCTAssertEqual(outcome(ControlTransfer(state: "running")), .keepWaiting)
        XCTAssertEqual(outcome(ControlTransfer(state: "finished", filesDone: 5, filesTotal: 5)), .reached)
        XCTAssertEqual(outcome(ControlTransfer(state: "interrupted", detail: "lost")), .failed("lost"))
        XCTAssertEqual(outcome(ControlTransfer(state: "stopped")), .failed("stopped"))
        guard case .failed = outcome(ControlTransfer(state: "finished", filesFailed: 2)) else {
            return XCTFail("files that were not copied must fail the wait")
        }
    }
}

final class ControlSocketTests: XCTestCase {
    private var path = ""
    private var servers: [ControlServer] = []

    override func setUp() {
        // Unix socket paths must stay short.
        path = "/tmp/sshctl-\(UUID().uuidString.prefix(8)).sock"
    }

    override func tearDown() {
        servers.forEach { $0.stop() }
        unlink(path)
    }

    private func serve(_ handler: @escaping ControlServer.Handler) throws -> ControlServer {
        let server = ControlServer(path: path, handler: handler)
        try server.start()
        servers.append(server)
        return server
    }

    func testARequestGetsItsAnswer() throws {
        _ = try serve { request in
            ControlResponse(ok: true, message: "\(request.command.rawValue) \(request.profile ?? "")")
        }
        let response = try ControlClient.send(ControlRequest(command: .connect, profile: "a1-ubuntu"), to: path)
        XCTAssertEqual(response, ControlResponse(ok: true, message: "connect a1-ubuntu"))
    }

    func testOnlyTheOwnerCanOpenTheSocket() throws {
        _ = try serve { _ in ControlResponse(ok: true) }
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
    }

    func testNothingListeningIsReportedAsSuch() {
        XCTAssertThrowsError(try ControlClient.send(ControlRequest(command: .status), to: path)) { error in
            XCTAssertEqual(error as? ControlSocketError, .notListening)
        }
    }

    func testStoppingRemovesTheSocketAndASecondServerIsRefused() throws {
        let first = try serve { _ in ControlResponse(ok: true) }
        XCTAssertThrowsError(try ControlServer(path: path) { _ in ControlResponse(ok: true) }.start()) { error in
            XCTAssertEqual(error as? ControlSocketError, .inUse)
        }
        first.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertThrowsError(try ControlClient.send(ControlRequest(command: .status), to: path))
    }

    func testASocketLeftByAnEndedAppIsReplaced() throws {
        // A bound socket nobody listens on, as a crashed app leaves it.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        close(fd)
        _ = try serve { _ in ControlResponse(ok: true, message: "new") }
        XCTAssertEqual(try ControlClient.send(ControlRequest(command: .status), to: path).message, "new")
    }

    func testAFileThatIsNotASocketIsLeftAlone() throws {
        try Data("keep".utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try ControlServer(path: path) { _ in ControlResponse(ok: true) }.start())
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "keep")
    }

    func testRequestsAreAnsweredAtTheSameTime() throws {
        _ = try serve { request in
            try? await Task.sleep(nanoseconds: 300_000_000)
            return ControlResponse(ok: true, message: request.profile)
        }
        let path = path
        let started = Date()
        let answers = UnsafeMutableBufferPointer<String?>.allocate(capacity: 8)
        defer { answers.deallocate() }
        answers.initialize(repeating: nil)
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            answers[index] = try? ControlClient.send(ControlRequest(command: .connect, profile: "\(index)"), to: path).message
        }
        XCTAssertEqual(Array(answers), (0..<8).map { "\($0)" })
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    /// The real tool against a test server: its output, exit codes and waiting.
    func testTheToolWaitsUntilConnected() throws {
        let tool = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("swiftsshvpnctl")
        guard FileManager.default.isExecutableFile(atPath: tool.path) else {
            throw XCTSkip("swiftsshvpnctl is not built next to the tests; run swift build first")
        }
        let polls = Counter()
        _ = try serve { request in
            switch request.command {
            case .connect:
                return ControlResponse(ok: true, message: "Connecting to \(request.profile ?? "").")
            case .status:
                let connected = polls.next() >= 2
                return ControlResponse(ok: true, status: ControlStatus(
                    state: connected ? "connected" : "connecting",
                    detail: "",
                    profile: "e2-ubuntu",
                    build: "test"
                ))
            default:
                return .failure("not in this test")
            }
        }
        func run(_ arguments: String...) throws -> (Int32, String) {
            let process = Process()
            process.executableURL = tool
            process.arguments = arguments
            process.environment = ["SWIFTSSHVPN_CONTROL_SOCKET": path]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let (code, output) = try run("connect", "e2-ubuntu", "--wait", "20")
        XCTAssertEqual(code, 0, output)
        XCTAssertTrue(output.contains("Connecting to e2-ubuntu."), output)
        XCTAssertTrue(output.contains("state: connected"), output)
        XCTAssertEqual(try run("log").0, 1)
        XCTAssertEqual(try run("connect").0, 2)
        stopAll()
        XCTAssertEqual(try run("status").0, 3)
    }

    private func stopAll() {
        servers.forEach { $0.stop() }
        servers = []
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value - 1
    }
}
