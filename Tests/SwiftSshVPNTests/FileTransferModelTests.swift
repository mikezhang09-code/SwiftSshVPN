import XCTest
import SwiftUI
import AppKit
import FileTransfer
@testable import SwiftSshVPN

@MainActor
final class FileTransferModelTests: XCTestCase {
    private var root: URL!
    private var log: [String] = []

    override func setUp() async throws {
        let base = try XCTUnwrap(realpath(NSTemporaryDirectory(), nil))
        defer { free(base) }
        root = URL(fileURLWithPath: String(cString: base)).appendingPathComponent("files-\(UUID().uuidString)")
        for folder in ["mac", "vps"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        log = []
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ text: String, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// A model whose "VPS" is this machine's own sftp-server, started in the `vps` folder.
    private func makeModel() -> FileTransferModel {
        let vps = root.appendingPathComponent("vps").path
        return FileTransferModel(
            macHome: TransferPath(root.appendingPathComponent("mac").path),
            makeLaunch: { _ in
                SftpLaunch(
                    executable: "/bin/sh",
                    arguments: ["-c", "cd \"$FOLDER\" && exec /usr/libexec/sftp-server"],
                    environment: ["FOLDER": vps]
                )
            },
            log: { [weak self] in self?.log.append($0) }
        )
    }

    private func profile() -> VPNProfile {
        var profile = VPNProfile()
        profile.name = "Tokyo"
        profile.hostname = "203.0.113.5"
        profile.username = "ubuntu"
        return profile
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out: \(what)")
    }

    private func openWindow(_ model: FileTransferModel) async throws {
        model.windowOpened(selectedProfile: profile())
        try await wait("both folders open") { model.mac.folder != nil && model.server.folder != nil }
    }

    func testCopyInBothDirections() async throws {
        try write("one", "mac/a.txt")
        try write("two", "mac/folder/b.txt")
        try write("three", "vps/c.txt")
        let model = makeModel()
        try await openWindow(model)
        XCTAssertEqual(model.mac.rows.map(\.name), ["folder", "a.txt"], "folders come first")
        XCTAssertEqual(model.server.rows.map(\.name), ["c.txt"])

        model.mac.selection = Set(model.mac.rows.map(\.id))
        model.copySelection(.upload)
        XCTAssertTrue(model.status.isBusy)
        try await wait("upload") { !model.status.isBusy }
        guard case .finished(let summary) = model.status.state else { return XCTFail("\(model.status.state)") }
        XCTAssertEqual(summary.copied, 2)
        try await wait("the list to show the new files") { model.server.rows.map(\.name) == ["folder", "a.txt", "c.txt"] }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("vps/folder/b.txt"), encoding: .utf8), "two")

        model.server.selection = Set(model.server.rows.filter { $0.name == "c.txt" }.map(\.id))
        model.copySelection(.download)
        try await wait("download") { model.mac.rows.map(\.name) == ["folder", "a.txt", "c.txt"] }
        XCTAssertFalse(log.contains { $0.contains(".txt") }, "file names stay out of the log")
        model.windowClosed()
        XCTAssertNil(model.server.folder)
    }

    func testConflictQuestion() async throws {
        try write("new", "mac/a.txt")
        try write("old", "vps/a.txt")
        let model = makeModel()
        try await openWindow(model)
        model.mac.selection = Set(model.mac.rows.map(\.id))

        model.copySelection(.upload)
        try await wait("question") { model.status.question != nil }
        model.status.answerQuestion(nil)
        try await wait("cancelled") { !model.status.isBusy }
        guard case .stopped = model.status.state else { return XCTFail("\(model.status.state)") }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("vps/a.txt"), encoding: .utf8), "old")

        model.copySelection(.upload)
        try await wait("question") { model.status.question != nil }
        let id = try XCTUnwrap(model.status.question?.conflicts.first?.id)
        model.status.answerQuestion([id: .replace])
        try await wait("replaced") { !model.status.isBusy }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("vps/a.txt"), encoding: .utf8), "new")
        model.windowClosed()
    }

    func testBrowsing() async throws {
        try write("x", "vps/folder/inside.txt")
        try write("x", "vps/.hidden")
        let model = makeModel()
        try await openWindow(model)
        let pane = model.server
        XCTAssertEqual(pane.rows.map(\.name), ["folder"])
        pane.showsHidden = true
        XCTAssertEqual(pane.rows.map(\.name), ["folder", ".hidden"])
        pane.selection = Set(pane.rows.map(\.id))
        pane.showsHidden = false
        XCTAssertEqual(pane.selectedPaths.count, 1, "a hidden row must not stay selected")

        pane.activate(Set(pane.rows.map(\.id)))
        try await wait("folder") { pane.rows.map(\.name) == ["inside.txt"] }
        XCTAssertEqual(pane.selection, [])
        pane.openParent()
        try await wait("parent") { pane.rows.map(\.name) == ["folder"] }

        pane.pathText = "missing"
        pane.openTypedPath()
        try await wait("error") { pane.errorText != nil }
        XCTAssertEqual(pane.rows.map(\.name), ["folder"], "the list stays on the last folder that opened")
        model.windowClosed()
    }

    func testTypedPaths() {
        let home = TransferPath("."), current = TransferPath("/var")
        func path(_ text: String) -> String { FilePaneModel.path(typed: text, home: home, current: current).display }
        XCTAssertEqual(path("~"), ".")
        XCTAssertEqual(path("~/a b"), "./a b")
        XCTAssertEqual(path(" /etc "), "/etc")
        XCTAssertEqual(path("log"), "/var/log")
    }

    func testSpeedIsAnAverageOfTheLastSeconds() {
        var meter = SpeedMeter()
        XCTAssertNil(meter.add(0, at: 100))
        XCTAssertEqual(meter.add(1_000, at: 101), 1_000)
        for second in 2...20 { _ = meter.add(UInt64(1_000 + (second - 1) * 5_000), at: 100 + TimeInterval(second)) }
        XCTAssertEqual(meter.add(1_000 + 20 * 5_000, at: 121) ?? 0, 5_000, accuracy: 1)
    }

    func testSftpArguments() {
        let interactive = ["-t", "-p", "2222", "-o", "ServerAliveInterval=15", "-i", "/k", "user@host"]
        let args = SshTerminalLaunchSpec.sftpArgs(fromInteractive: interactive, canPrompt: false)
        XCTAssertEqual(Array(args.suffix(3)), ["-s", "user@host", "sftp"])
        XCTAssertFalse(args.contains("-t"))
        XCTAssertTrue(args.contains("BatchMode=yes"))
        // ssh keeps the first value of an option.
        XCTAssertEqual(args.first { $0.hasPrefix("ServerAliveInterval") }, "ServerAliveInterval=5")
        XCTAssertFalse(SshTerminalLaunchSpec.sftpArgs(fromInteractive: interactive, canPrompt: true).contains("BatchMode=yes"))
        XCTAssertEqual(SshTerminalLaunchSpec.sftpArgs(fromInteractive: [], canPrompt: true), [])
    }

    /// Draws the window into PNG files when `UI_SNAPSHOT_DIR` is set, so it can be looked at
    /// without a Mac at hand. CI keeps them.
    func testDrawWindow() async throws {
        guard let path = ProcessInfo.processInfo.environment["UI_SNAPSHOT_DIR"] else { throw XCTSkip("UI_SNAPSHOT_DIR is not set") }
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["报告.pdf", "photo 1.jpg", "notes.txt", "Projects/x", "照片/y"] { try write(String(repeating: "x", count: 3_000), "mac/\(name)") }
        for name in ["data.csv", "backup/x", "www/index.html", "deploy.sh"] { try write("x", "vps/\(name)") }
        let model = makeModel()
        try await openWindow(model)
        model.mac.selection = Set(model.mac.rows.suffix(2).map(\.id))
        let window = FileTransferWindowView(model: model)
        try await draw(window, size: NSSize(width: 1000, height: 600), to: folder.appendingPathComponent("1-idle.png"))

        var progress = TransferProgress()
        progress.phase = .copying
        progress.filesTotal = 12
        progress.filesDone = 4
        progress.bytesTotal = 250_000_000
        progress.bytesDone = 170_000_000
        progress.currentName = "Projects/design/报告 final version.pdf"
        model.status.show(.running(progress), direction: .upload)
        try await draw(window, size: NSSize(width: 1000, height: 600), to: folder.appendingPathComponent("2-running.png"))
        model.status.show(.interrupted(progress, reason: "The connection was lost: ssh: connect to host 203.0.113.5 port 22: Operation timed out"), direction: .upload)
        try await draw(window, size: NSSize(width: 760, height: 420), to: folder.appendingPathComponent("3-interrupted-small.png"))
        var summary = TransferSummary()
        summary.copied = 11
        summary.skipped = 2
        summary.problems = [TransferProblem(name: "a", reason: "b")]
        model.status.show(.finished(summary), direction: .upload)
        try await draw(window, size: NSSize(width: 1000, height: 600), to: folder.appendingPathComponent("4-finished.png"))

        let info = FileInfo(kind: .file, size: 2_100_000, modified: 1_790_000_000, permissions: 0o644)
        let conflicts = (0..<3).map { TransferConflict(id: $0, name: "Projects/file \($0).txt", source: info, existing: info) }
        try await draw(ConflictSheet(conflicts: conflicts) { _ in }, size: NSSize(width: 560, height: 400), to: folder.appendingPathComponent("5-conflicts.png"))
        model.windowClosed()
    }

    private func draw(_ view: some View, size: NSSize, to url: URL) async throws {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(size)
        window.orderFrontRegardless()
        try await Task.sleep(nanoseconds: 700_000_000)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        window.close()
    }
}
