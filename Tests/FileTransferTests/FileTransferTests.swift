import XCTest
@testable import FileTransfer

/// These tests run against the system's real `sftp-server`, started directly instead of over ssh.
final class FileTransferTests: XCTestCase {
    private var root: URL!
    private var mac: URL!
    private var server: URL!

    private static let sftpServer = ["/usr/libexec/sftp-server", "/usr/lib/openssh/sftp-server"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    override func setUpWithError() throws {
        signal(SIGPIPE, SIG_IGN)
        try XCTSkipIf(Self.sftpServer == nil, "no sftp-server on this machine")
        // The temporary folder is behind a link on macOS; the server answers with real paths.
        let base = try XCTUnwrap(realpath(NSTemporaryDirectory(), nil))
        defer { free(base) }
        root = URL(fileURLWithPath: String(cString: base)).appendingPathComponent("file-transfer-\(UUID().uuidString)")
        mac = root.appendingPathComponent("mac")
        server = root.appendingPathComponent("server")
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: server, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - Helpers

    private static func launch(_ script: String? = nil) -> SftpLaunch {
        guard let script else { return SftpLaunch(executable: sftpServer!, arguments: [], environment: [:]) }
        return SftpLaunch(
            executable: "/bin/sh", arguments: ["-c", script],
            environment: ["SERVER": sftpServer!, "PATH": "/usr/bin:/bin"]
        )
    }

    @Sendable private static func noConflicts(_ conflicts: [TransferConflict]) async -> [Int: ConflictChoice]? {
        XCTFail("unexpected conflicts: \(conflicts.map(\.name))")
        return nil
    }

    private static func answer(_ choice: ConflictChoice) -> TransferJob.ResolveConflicts {
        { conflicts in Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, choice) }) }
    }

    private func job(
        _ direction: TransferDirection,
        _ names: [String],
        settings: TransferSettings = TransferSettings(),
        connect: @escaping TransferJob.Connect = { try await FileTransferTests.launch().connect() },
        resolve: @escaping TransferJob.ResolveConflicts = FileTransferTests.noConflicts,
        onProgress: @escaping @Sendable (TransferProgress) -> Void = { _ in }
    ) -> TransferJob {
        let (from, to) = direction == .upload ? (mac!, server!) : (server!, mac!)
        return TransferJob(
            direction: direction,
            sources: names.map { TransferPath(from.path).appending($0) },
            destination: TransferPath(to.path),
            serverName: "user@test:22",
            settings: settings,
            connect: connect,
            resolveConflicts: resolve,
            onProgress: onProgress
        )
    }

    @discardableResult
    private func write(_ data: Data, _ folder: URL, _ name: String, mode: Int = 0o644, modified: TimeInterval = 1_700_000_000) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: mode, .modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: url.path
        )
        return url
    }

    private func text(_ folder: URL, _ name: String) -> String? {
        try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }

    private func mode(_ folder: URL, _ name: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    private func names(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// Data in which every stretch is different, so a misplaced block is noticed.
    private static func pattern(_ count: Int, seed: UInt64 = 42) -> Data {
        var state = seed
        var words: [UInt64] = []
        words.reserveCapacity(count / 8 + 1)
        while words.count * 8 < count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            words.append(state)
        }
        return words.withUnsafeBytes { Data($0.prefix(count)) }
    }

    // MARK: - Paths

    func testPathParts() {
        XCTAssertEqual(TransferPath("/a/b").parent, TransferPath("/a"))
        XCTAssertEqual(TransferPath("/a/").parent, TransferPath("/"))
        XCTAssertEqual(TransferPath("/").parent, TransferPath("/"))
        XCTAssertEqual(TransferPath("/a/b/").name, Array("b".utf8))
        XCTAssertEqual(TransferPath("/").name, [])
        XCTAssertEqual(TransferPath("/").appending("a"), TransferPath("/a"))
        XCTAssertEqual(TransferPath("/a").appending("b"), TransferPath("/a/b"))
    }

    func testNamesThatWouldLeaveTheFolderAreRefused() {
        for name in ["", ".", "..", "a/b", "../a", "/etc", "a\0b"] {
            XCTAssertFalse(TransferPath.isSafeName(Array(name.utf8)), name)
        }
        for name in ["a", "...", ".hidden", "照片 1.jpg", "-rf"] {
            XCTAssertTrue(TransferPath.isSafeName(Array(name.utf8)), name)
        }
    }

    func testNumberedNames() {
        func numbered(_ name: String) -> String { String(decoding: TransferPlan.numbered(Array(name.utf8), 2), as: UTF8.self) }
        XCTAssertEqual(numbered("photo.jpg"), "photo 2.jpg")
        XCTAssertEqual(numbered(".profile"), ".profile 2")
        XCTAssertEqual(numbered("Makefile"), "Makefile 2")
    }

    // MARK: - Browsing

    func testListingShowsKindsAndLinkTargets() async throws {
        try write(Data("hello".utf8), server, "文件 1.txt")
        try write(Data(), server, "folder/inside")
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: server.appendingPathComponent("toFolder").path, withDestinationPath: "folder")
        try fm.createSymbolicLink(atPath: server.appendingPathComponent("broken").path, withDestinationPath: "nowhere")

        let connection = try await Self.launch().connect()
        defer { connection.close() }
        for side in [RemoteFiles(connection), LocalFiles()] as [any FileSide] {
            let entries = try await side.list(TransferPath(server.path))
            let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.displayName, $0) })
            XCTAssertEqual(Set(byName.keys), ["文件 1.txt", "folder", "toFolder", "broken"])
            XCTAssertEqual(byName["文件 1.txt"]?.info.size, 5)
            XCTAssertEqual(byName["文件 1.txt"]?.info.modified, 1_700_000_000)
            XCTAssertEqual(byName["folder"]?.info.kind, .directory)
            XCTAssertEqual(byName["toFolder"]?.info.kind, .symlink)
            XCTAssertEqual(byName["toFolder"]?.resolved?.kind, .directory)
            XCTAssertNotNil(byName["broken"])
            XCTAssertNil(byName["broken"]?.resolved)

            let missing = try await side.info(TransferPath(server.path).appending("missing"), followLinks: true)
            XCTAssertNil(missing)
            let real = try await side.realPath(TransferPath(server.path).appending("folder/.."))
            XCTAssertEqual(real, TransferPath(server.path))
        }
    }

    func testListingALargeFolder() async throws {
        for index in 0..<1_000 { try Data().write(to: server.appendingPathComponent("file-\(index)")) }
        let connection = try await Self.launch().connect()
        defer { connection.close() }
        let entries = try await RemoteFiles(connection).list(TransferPath(server.path))
        XCTAssertEqual(Set(entries.map(\.displayName)).count, 1_000)
        XCTAssertEqual(entries.count, 1_000)
    }

    func testSessionReconnectsAfterALoss() async throws {
        let opened = Counter()
        let session = SftpSession {
            opened.add()
            return try await Self.launch().connect()
        }
        let folder = TransferPath(server.path)
        _ = try await session.withFiles { try await $0.list(folder) }
        try await session.files().connection.close()
        _ = try await session.withFiles { try await $0.list(folder) }
        XCTAssertEqual(opened.value, 2)
        await session.close()
        do {
            _ = try await session.files()
            XCTFail("a closed session must not reconnect")
        } catch is CancellationError {}
    }

    // MARK: - Copying

    func testRoundTripOfAFolder() async throws {
        let big = Self.pattern(5_000_001)
        try write(big, mac, "项目/big file.bin")
        try write(Data("#!/bin/sh\n".utf8), mac, "项目/scripts/run.sh", mode: 0o755)
        try write(Data(), mac, "项目/empty")
        try write(Data("x".utf8), mac, "single.txt", mode: 0o664)
        try FileManager.default.createDirectory(at: mac.appendingPathComponent("项目/no files"), withIntermediateDirectories: true)

        let last = Box(TransferProgress())
        let uploaded = try await job(.upload, ["项目", "single.txt"], onProgress: { last.set($0) }).run()
        XCTAssertEqual(uploaded.copied, 4)
        XCTAssertEqual(uploaded.problems, [])
        XCTAssertEqual(last.value.filesDone, 4)
        XCTAssertEqual(last.value.bytesDone, last.value.bytesTotal)
        XCTAssertEqual(last.value.bytesMoved, UInt64(big.count) + 11)
        XCTAssertEqual(try names(server), ["single.txt", "项目"].sorted())
        XCTAssertEqual(try names(server.appendingPathComponent("项目")), ["big file.bin", "empty", "no files", "scripts"])
        XCTAssertEqual(try Data(contentsOf: server.appendingPathComponent("项目/big file.bin")), big)
        XCTAssertEqual(try mode(server, "项目/scripts/run.sh"), 0o755)
        XCTAssertEqual(try mode(server, "single.txt"), 0o644, "others must not get write access")

        try FileManager.default.removeItem(at: mac.appendingPathComponent("项目"))
        let downloaded = try await job(.download, ["项目"]).run()
        XCTAssertEqual(downloaded.copied, 3)
        XCTAssertEqual(try Data(contentsOf: mac.appendingPathComponent("项目/big file.bin")), big)
        let attributes = try FileManager.default.attributesOfItem(atPath: mac.appendingPathComponent("项目/big file.bin").path)
        XCTAssertEqual((attributes[.modificationDate] as? Date)?.timeIntervalSince1970, 1_700_000_000)
    }

    func testManySmallFiles() async throws {
        for index in 0..<300 { try write(Data("\(index)".utf8), server, "many/\(index % 7)/\(index)") }
        let summary = try await job(.download, ["many"]).run()
        XCTAssertEqual(summary.copied, 300)
        for index in 0..<300 { XCTAssertEqual(text(mac, "many/\(index % 7)/\(index)"), "\(index)") }
    }

    func testConflictChoices() async throws {
        for direction in [TransferDirection.upload, .download] {
            let (from, to) = direction == .upload ? (mac!, server!) : (server!, mac!)
            try write(Data("new".utf8), from, "d/a.txt", mode: 0o644)
            try write(Data("old".utf8), to, "d/a.txt", mode: 0o600)

            let skipped = try await job(direction, ["d"], resolve: Self.answer(.skip)).run()
            XCTAssertEqual(skipped.copied, 0)
            XCTAssertEqual(skipped.skipped, 1)
            XCTAssertEqual(text(to, "d/a.txt"), "old")

            let both = try await job(direction, ["d"], resolve: Self.answer(.keepBoth)).run()
            XCTAssertEqual(both.copied, 1)
            XCTAssertEqual(text(to, "d/a.txt"), "old")
            XCTAssertEqual(text(to, "d/a 2.txt"), "new")

            let replaced = try await job(direction, ["d"], resolve: Self.answer(.replace)).run()
            XCTAssertEqual(replaced.copied, 1)
            XCTAssertEqual(text(to, "d/a.txt"), "new")
            XCTAssertEqual(try mode(to, "d/a.txt"), 0o600, "a replaced file keeps its permissions")
            XCTAssertEqual(try names(to.appendingPathComponent("d")), ["a 2.txt", "a.txt"])

            try FileManager.default.removeItem(at: from.appendingPathComponent("d"))
            try FileManager.default.removeItem(at: to.appendingPathComponent("d"))
        }
    }

    func testCancellingAtTheConflictQuestionWritesNothing() async throws {
        try write(Data("new".utf8), mac, "a")
        try write(Data("new".utf8), mac, "b")
        try write(Data("old".utf8), server, "a")
        do {
            _ = try await job(.upload, ["a", "b"], resolve: { _ in nil }).run()
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(try names(server), ["a"])
        XCTAssertEqual(text(server, "a"), "old")
    }

    func testReplacingThroughALinkKeepsTheLink() async throws {
        try write(Data("old".utf8), server, "real/config")
        let link = server.appendingPathComponent("config").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "real/config")
        try write(Data("new".utf8), mac, "config")
        _ = try await job(.upload, ["config"], resolve: Self.answer(.replace)).run()
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), "real/config")
        XCTAssertEqual(text(server, "real/config"), "new")
    }

    func testLinksAndSpecialFiles() async throws {
        try write(Data("content".utf8), server, "d/file")
        let folder = server.appendingPathComponent("d")
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: folder.appendingPathComponent("fileLink").path, withDestinationPath: "file")
        try fm.createSymbolicLink(atPath: folder.appendingPathComponent("loop").path, withDestinationPath: ".")
        try fm.createSymbolicLink(atPath: folder.appendingPathComponent("broken").path, withDestinationPath: "nowhere")
        XCTAssertEqual(mkfifo(folder.appendingPathComponent("pipe").path, 0o600), 0)

        let summary = try await job(.download, ["d"]).run()
        XCTAssertEqual(summary.copied, 2)
        XCTAssertEqual(text(mac, "d/fileLink"), "content")
        XCTAssertEqual(Set(summary.problems.map(\.name)), ["d/loop", "d/broken", "d/pipe"])
        XCTAssertEqual(try names(mac.appendingPathComponent("d")), ["file", "fileLink"])
    }

    func testAFileThatCannotBeReadDoesNotStopTheOthers() async throws {
        try XCTSkipIf(geteuid() == 0, "root can read everything")
        for direction in [TransferDirection.upload, .download] {
            let (from, to) = direction == .upload ? (mac!, server!) : (server!, mac!)
            try write(Data("secret".utf8), from, "e/closed", mode: 0)
            try write(Data("ok".utf8), from, "e/open")
            let summary = try await job(direction, ["e"]).run()
            XCTAssertEqual(summary.copied, 1)
            XCTAssertEqual(summary.problems.map(\.name), ["e/closed"])
            XCTAssertEqual(try names(to.appendingPathComponent("e")), ["open"], "no partial file may stay behind")
            try FileManager.default.removeItem(at: mac.appendingPathComponent("e"))
            try FileManager.default.removeItem(at: server.appendingPathComponent("e"))
        }
    }

    func testAFolderThatCannotBeCreated() async throws {
        try XCTSkipIf(geteuid() == 0, "root can write everywhere")
        try write(Data("x".utf8), mac, "f/sub/deep/file")
        try write(Data("y".utf8), mac, "f/other")
        let existing = server.appendingPathComponent("f")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: existing.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: existing.path) }
        let summary = try await job(.upload, ["f"]).run()
        XCTAssertEqual(summary.copied, 0)
        XCTAssertEqual(Set(summary.problems.map(\.name)), ["f/sub", "f/sub/deep/file", "f/other"])
    }

    func testAFileAndAFolderWithTheSameName() async throws {
        try write(Data("x".utf8), mac, "one")
        try write(Data("x".utf8), mac, "two/inside")
        try write(Data("y".utf8), server, "one/inside")
        try write(Data("y".utf8), server, "two")
        let summary = try await job(.upload, ["one", "two"]).run()
        XCTAssertEqual(summary.copied, 0)
        XCTAssertEqual(summary.problems.map(\.name), ["one", "two"])
        XCTAssertEqual(text(server, "two"), "y")
    }

    /// Linux can hold `README` and `readme` side by side; a Mac normally cannot.
    func testNamesThatDifferOnlyInCaseAreKeptApart() async throws {
        let source = ListedFiles(tree: [
            "/s/d": ["README", "readme", "Readme"],
            "/s": []
        ])
        let target = ListedFiles(tree: ["/t": ["d/"], "/t/d": ["readme"]], ignoresCase: true)
        var plan = try await TransferPlan.scan(
            sources: [TransferPath("/s/d")], from: source, to: TransferPath("/t"), on: target, onFound: { _ in }
        )
        XCTAssertEqual(plan.conflicts.map(\.name), ["d/README"])
        plan.resolve([plan.conflicts[0].id: .replace])
        XCTAssertEqual(plan.files.map(\.destination.display), ["/t/d/readme", "/t/d/Readme 2", "/t/d/readme 3"])
    }

    // MARK: - Lost connections

    func testUploadAndDownloadContinueAfterALostConnection() async throws {
        let data = Self.pattern(9_000_000)
        for (direction, fault) in [
            (TransferDirection.upload, FaultyProxy.Fault.cutAfterSending(5_000_000)),
            (.download, .cutAfterReceiving(5_000_000))
        ] {
            let (from, to) = direction == .upload ? (mac!, server!) : (server!, mac!)
            try write(data, from, "big")
            let opened = Counter()
            let last = Box(TransferProgress())
            let phases = Box<[TransferProgress.Phase]>([])
            var settings = TransferSettings()
            settings.reconnectDelays = [0.05]
            let summary = try await job(direction, ["big"], settings: settings, connect: {
                opened.add()
                if opened.value == 1 { return try await FaultyProxy.connect(Self.sftpServer!, fault) }
                return try await Self.launch().connect()
            }, onProgress: { progress in
                last.set(progress)
                phases.update { if $0.last != progress.phase { $0.append(progress.phase) } }
            }).run()
            XCTAssertEqual(summary.copied, 1)
            XCTAssertEqual(summary.problems, [])
            XCTAssertEqual(opened.value, 2)
            XCTAssertEqual(try Data(contentsOf: to.appendingPathComponent("big")), data)
            XCTAssertEqual(try names(to), ["big"])
            XCTAssertTrue(phases.value.contains(.reconnecting))
            XCTAssertEqual(last.value.bytesDone, UInt64(data.count))
            XCTAssertLessThan(last.value.bytesMoved, 12_500_000, "it must not start from the beginning")
            try FileManager.default.removeItem(at: mac.appendingPathComponent("big"))
            try FileManager.default.removeItem(at: server.appendingPathComponent("big"))
        }
    }

    func testAJobThatGaveUpCanBeResumed() async throws {
        let data = Self.pattern(9_000_000)
        try write(data, server, "big")
        let opened = Counter()
        var settings = TransferSettings()
        settings.reconnectDelays = [0.02]
        settings.reconnectLimit = 0.2
        let transfer = job(.download, ["big"], settings: settings, connect: {
            opened.add()
            if opened.value == 1 { return try await FaultyProxy.connect(Self.sftpServer!, .cutAfterReceiving(5_000_000)) }
            if opened.value < 1_000 { throw SftpError.connectionLost("no network") }
            return try await Self.launch().connect()
        })
        do {
            _ = try await transfer.run()
            XCTFail("expected the job to give up")
        } catch let error as SftpError {
            XCTAssertEqual(error, .connectionLost("no network"))
        }
        XCTAssertTrue(transfer.hasPartialFiles)
        XCTAssertNil(text(mac, "big"), "the final name must not exist yet")
        opened.set(1_000)
        let summary = try await transfer.run()
        XCTAssertEqual(summary.copied, 1)
        XCTAssertEqual(try Data(contentsOf: mac.appendingPathComponent("big")), data)
        XCTAssertFalse(transfer.hasPartialFiles)
    }

    func testAChangedSourceIsNotJoinedToItsOldPartialFile() async throws {
        try write(Self.pattern(9_000_000), server, "big")
        let newer = Self.pattern(9_000_000, seed: 7)
        let opened = Counter()
        var settings = TransferSettings()
        settings.reconnectDelays = [0.02]
        let folder = server!
        let summary = try await job(.download, ["big"], settings: settings, connect: {
            opened.add()
            if opened.value == 1 { return try await FaultyProxy.connect(Self.sftpServer!, .cutAfterReceiving(5_000_000)) }
            try newer.write(to: folder.appendingPathComponent("big"))
            return try await Self.launch().connect()
        }).run()
        XCTAssertEqual(summary.copied, 1)
        XCTAssertEqual(try Data(contentsOf: mac.appendingPathComponent("big")), newer)
        XCTAssertEqual(try names(mac), ["big"], "the old partial file must be removed")
    }

    func testALostAnswerToTheRenameCountsAsCopied() async throws {
        try write(Data("content".utf8), mac, "a")
        let opened = Counter()
        var settings = TransferSettings()
        settings.reconnectDelays = [0.02]
        let summary = try await job(.upload, ["a"], settings: settings, connect: {
            opened.add()
            if opened.value > 1 { return try await Self.launch().connect() }
            return try await FaultyProxy.connect(Self.sftpServer!, .cutAfterRequest(SftpType.rename))
        }).run()
        XCTAssertEqual(opened.value, 2)
        XCTAssertEqual(summary.problems, [])
        XCTAssertEqual(summary.copied, 1)
        XCTAssertEqual(try names(server), ["a"])
    }

    func testANewJobContinuesThePartialFileOfAnEarlierOne() async throws {
        // The scan finds the earlier job's partial copy; new files are not looked up one by one.
        let data = Self.pattern(9_000_000)
        try write(data, server, "big")
        try write(Data("small".utf8), server, "small")
        var settings = TransferSettings()
        settings.reconnectDelays = [0.02]
        settings.reconnectLimit = 0.2
        let opened = Counter()
        let first = job(.download, ["big"], settings: settings, connect: {
            opened.add()
            if opened.value > 1 { throw SftpError.connectionLost("no network") }
            return try await FaultyProxy.connect(Self.sftpServer!, .cutAfterReceiving(5_000_000))
        })
        do {
            _ = try await first.run()
            XCTFail("expected the first job to give up")
        } catch is SftpError {}
        XCTAssertTrue(first.hasPartialFiles)

        let last = Box(TransferProgress())
        let summary = try await job(.download, ["big", "small"], onProgress: { last.set($0) }).run()
        XCTAssertEqual(summary.copied, 2)
        XCTAssertEqual(try Data(contentsOf: mac.appendingPathComponent("big")), data)
        XCTAssertEqual(text(mac, "small"), "small")
        XCTAssertEqual(try names(mac), ["big", "small"])
        XCTAssertLessThan(last.value.bytesMoved, 9_000_000, "it must continue the earlier partial copy, not start again")
    }

    // MARK: - Large files over several connections

    func testASplitCopyNeverGetsAWindowAheadOfItsFirstGap() {
        let split = SplitCopy(start: 100, size: 138, piece: 4, window: 12)
        XCTAssertEqual(split.take(), .piece(offset: 100, count: 4))
        XCTAssertEqual(split.take(), .piece(offset: 104, count: 4))
        XCTAssertEqual(split.take(), .piece(offset: 108, count: 4))
        XCTAssertEqual(split.take(), .wait)
        // A later piece first: the first gap is still at 100.
        XCTAssertEqual(split.wrote(at: 104, count: 4), 104)
        XCTAssertEqual(split.take(), .wait)
        // A piece written in two parts, as after a short read.
        split.wrote(at: 100, count: 1)
        XCTAssertEqual(split.take(), .wait)
        XCTAssertEqual(split.wrote(at: 101, count: 3), 108)
        XCTAssertEqual(split.take(), .piece(offset: 112, count: 4))
        XCTAssertEqual(split.take(), .piece(offset: 116, count: 4))
        XCTAssertEqual(split.take(), .wait)
        for offset in stride(from: UInt64(108), to: 120, by: 4) { split.wrote(at: offset, count: 4) }
        var offsets: [UInt64] = []
        while case .piece(let offset, let count) = split.take() {
            offsets.append(offset)
            split.wrote(at: offset, count: count)
        }
        XCTAssertEqual(offsets, [120, 124, 128, 132, 136], "the last piece is the short one")
        XCTAssertEqual(split.take(), .finished)
        XCTAssertTrue(split.isComplete)
    }

    private static func splitSettings() -> TransferSettings {
        var settings = TransferSettings()
        settings.chunkBytes = 16 * 1024
        settings.windowBytes = 128 * 1024
        settings.splitFileBytes = 1_000_000
        settings.splitWindowBytes = 512 * 1024
        settings.reconnectDelays = [0.02]
        return settings
    }

    func testALargeFileIsCopiedOverSeveralConnections() async throws {
        let data = Self.pattern(4_000_000)
        for direction in [TransferDirection.upload, .download] {
            let (from, to) = direction == .upload ? (mac!, server!) : (server!, mac!)
            try write(data, from, "big")
            let opened = Counter()
            let most = Box(0)
            let summary = try await job(direction, ["big"], settings: Self.splitSettings(), connect: {
                opened.add()
                return try await FaultyProxy.connect(Self.sftpServer!, .nothing, packetDelay: 1_000)
            }, onProgress: { progress in most.update { $0 = max($0, progress.connections) } }).run()
            XCTAssertEqual(summary.copied, 1)
            XCTAssertEqual(summary.problems, [])
            XCTAssertEqual(try Data(contentsOf: to.appendingPathComponent("big")), data)
            XCTAssertEqual(try names(to), ["big"])
            XCTAssertEqual(opened.value, 4)
            XCTAssertEqual(most.value, 4)
            try FileManager.default.removeItem(at: mac.appendingPathComponent("big"))
            try FileManager.default.removeItem(at: server.appendingPathComponent("big"))
        }
    }

    func testASplitCopyFinishedByTheOtherConnectionsSucceeds() async throws {
        // A window of two pieces keeps most connections waiting for their turn, so the job's
        // own connection is often waiting when another writes the last piece and the rest are
        // cancelled. That must not fail the copy.
        var settings = Self.splitSettings()
        settings.splitWindowBytes = 32 * 1024
        let data = Self.pattern(3_000_000)
        for direction in [TransferDirection.upload, .download] {
            let (from, to) = direction == .upload ? (mac!, server!) : (server!, mac!)
            for round in 1...8 {
                try write(data, from, "big")
                let most = Box(0)
                // Slowed so the extra connections join before the file is done.
                let summary = try await job(direction, ["big"], settings: settings, connect: {
                    try await FaultyProxy.connect(Self.sftpServer!, .nothing, packetDelay: 1_000)
                }, onProgress: { progress in most.update { $0 = max($0, progress.connections) } }).run()
                XCTAssertEqual(summary.copied, 1, "\(direction) round \(round)")
                XCTAssertGreaterThanOrEqual(most.value, 3, "the extra connections must take part")
                XCTAssertEqual(summary.problems, [])
                XCTAssertGreaterThanOrEqual(summary.bytesMoved, UInt64(data.count))
                XCTAssertEqual(summary.bytesTotal, UInt64(data.count))
                XCTAssertEqual(try Data(contentsOf: to.appendingPathComponent("big")), data)
                try FileManager.default.removeItem(at: mac.appendingPathComponent("big"))
                try FileManager.default.removeItem(at: server.appendingPathComponent("big"))
            }
        }
    }

    func testASplitCopyContinuesAfterOneOfItsConnectionsIsLost() async throws {
        let data = Self.pattern(4_000_000)
        for (direction, fault) in [
            (TransferDirection.upload, FaultyProxy.Fault.cutAfterSending(300_000)),
            (.download, .cutAfterReceiving(300_000))
        ] {
            let (from, to) = direction == .upload ? (mac!, server!) : (server!, mac!)
            try write(data, from, "big")
            let opened = Counter()
            let last = Box(TransferProgress())
            let summary = try await job(direction, ["big"], settings: Self.splitSettings(), connect: {
                // The second is the first extra connection.
                let number = opened.add()
                return try await FaultyProxy.connect(
                    Self.sftpServer!, number == 2 ? fault : .nothing, packetDelay: 1_000
                )
            }, onProgress: { last.set($0) }).run()
            XCTAssertEqual(summary.copied, 1)
            XCTAssertEqual(summary.problems, [])
            XCTAssertEqual(try Data(contentsOf: to.appendingPathComponent("big")), data)
            XCTAssertEqual(try names(to), ["big"])
            XCTAssertGreaterThan(opened.value, 4, "the lost connection is opened again")
            // Copied again: at most the stretch that may have gaps.
            XCTAssertLessThan(last.value.bytesMoved, 4_600_000, "it must not start from the beginning")
            try FileManager.default.removeItem(at: mac.appendingPathComponent("big"))
            try FileManager.default.removeItem(at: server.appendingPathComponent("big"))
        }
    }

    func testALargeFileNeedsNoExtraConnections() async throws {
        let data = Self.pattern(3_000_000)
        try write(data, server, "big")
        let opened = Counter()
        let most = Box(0)
        let summary = try await job(.download, ["big"], settings: Self.splitSettings(), connect: {
            opened.add()
            if opened.value > 1 { throw SftpError.rejected("no more logins") }
            return try await Self.launch().connect()
        }, onProgress: { progress in most.update { $0 = max($0, progress.connections) } }).run()
        XCTAssertEqual(summary.copied, 1)
        XCTAssertEqual(summary.problems, [])
        XCTAssertEqual(try Data(contentsOf: mac.appendingPathComponent("big")), data)
        XCTAssertEqual(most.value, 1)
    }

    func testANewJobContinuesASplitPartialFile() async throws {
        let data = Self.pattern(4_000_000)
        try write(data, server, "big")
        var settings = Self.splitSettings()
        settings.reconnectLimit = 0.2
        let opened = Counter()
        let first = job(.download, ["big"], settings: settings, connect: {
            switch opened.add() {
            case 1: return try await FaultyProxy.connect(Self.sftpServer!, .cutAfterReceiving(500_000), packetDelay: 1_000)
            case 2...4: return try await FaultyProxy.connect(Self.sftpServer!, .nothing, packetDelay: 1_000)
            default: throw SftpError.connectionLost("no network")
            }
        })
        do {
            _ = try await first.run()
            XCTFail("expected the first job to give up")
        } catch is SftpError {}
        XCTAssertTrue(first.hasPartialFiles)
        XCTAssertNil(text(mac, "big"), "the final name must not exist yet")

        let last = Box(TransferProgress())
        let summary = try await job(.download, ["big"], settings: Self.splitSettings(), onProgress: { last.set($0) }).run()
        XCTAssertEqual(summary.copied, 1)
        XCTAssertEqual(try Data(contentsOf: mac.appendingPathComponent("big")), data)
        XCTAssertEqual(try names(mac), ["big"])
        XCTAssertLessThan(last.value.bytesMoved, 4_000_000, "it must continue the earlier partial copy")
    }

    func testASilentConnectionIsClosedSoTheJobReconnects() async throws {
        let data = Self.pattern(3_000_000)
        try write(data, mac, "big")
        let opened = Counter()
        let transfer = job(.upload, ["big"], connect: {
            opened.add()
            // The first connection passes a megabyte on and then goes silent, like a network
            // that changed under it.
            if opened.value == 1 { return try await FaultyProxy.connect(Self.sftpServer!, .stallAfterSending(1_000_000)) }
            return try await Self.launch().connect()
        })
        let running = Task { try await transfer.run() }
        for _ in 0..<500 where !transfer.hasPartialFiles { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 500_000_000)
        let answered = await transfer.checkConnection(within: 0.5)
        XCTAssertEqual(answered, false)
        let summary = try await running.value
        XCTAssertEqual(summary.copied, 1)
        XCTAssertEqual(opened.value, 2)
        XCTAssertEqual(try Data(contentsOf: server.appendingPathComponent("big")), data)
    }

    func testAConnectionThatAnswersStaysOpen() async throws {
        let connection = try await Self.launch().connect()
        defer { connection.close() }
        let answered = await connection.checkAlive(within: 5)
        XCTAssertTrue(answered)
        XCTAssertTrue(connection.isOpen)
        _ = try await RemoteFiles(connection).list(TransferPath(server.path))
    }

    func testCancellingRemovesThePartialFile() async throws {
        try write(Self.pattern(3_000_000), mac, "big")
        // Passes the first megabyte on and then stalls, like a dead network.
        let transfer = job(.upload, ["big"], connect: {
            try await FaultyProxy.connect(Self.sftpServer!, .stallAfterSending(1_000_000))
        })
        let running = Task { try await transfer.run() }
        for _ in 0..<500 where !transfer.hasPartialFiles { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        running.cancel()
        do {
            _ = try await running.value
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        let connection = try await Self.launch().connect()
        defer { connection.close() }
        await transfer.removePartialFiles(server: RemoteFiles(connection))
        XCTAssertEqual(try names(server), [])
    }

    // MARK: - Starting

    func testStartFailures() async throws {
        func failure(_ script: String, timeout: TimeInterval = 10) async -> SftpError? {
            do {
                try await Self.launch(script).connect(timeout: timeout).close()
                return nil
            } catch {
                return error as? SftpError
            }
        }
        let denied = await failure("echo 'user@host: Permission denied (publickey).' >&2; exit 255")
        XCTAssertEqual(denied, .rejected("The login failed: user@host: Permission denied (publickey)."))
        let unreachable = await failure("echo 'ssh: connect to host h port 22: Operation timed out' >&2; exit 255")
        XCTAssertEqual(unreachable, .connectionLost("ssh: connect to host h port 22: Operation timed out"))
        let off = await failure("echo 'subsystem request failed on channel 0' >&2; exit 1")
        XCTAssertEqual(off, .rejected("File transfer (SFTP) is turned off on this server."))
        let noisy = await failure("echo 'Welcome to my server'; exec \"$SERVER\"")
        guard case .rejected(let reason)? = noisy else { return XCTFail("\(String(describing: noisy))") }
        XCTAssertTrue(reason.contains(".bashrc"))
        let silent = await failure("exec sleep 30", timeout: 0.3)
        XCTAssertEqual(silent, .connectionLost("the server did not answer in time"))
    }

    func testAFirstConnectionMadeDuringANetworkChangeIsTriedAgain() async throws {
        try write(Data("x".utf8), mac, "a")
        let opened = Counter()
        var settings = TransferSettings()
        settings.reconnectDelays = [0.02]
        let summary = try await job(.upload, ["a"], settings: settings, connect: {
            opened.add()
            if opened.value < 3 {
                throw SftpError.connectionLost("ssh: connect to host h port 22: Can't assign requested address")
            }
            return try await Self.launch().connect()
        }).run()
        XCTAssertEqual(opened.value, 3)
        XCTAssertEqual(summary.copied, 1)
        XCTAssertEqual(text(server, "a"), "x")
    }

    func testAFirstConnectionStillFailingAfterTheLimitStops() async throws {
        try write(Data("x".utf8), mac, "a")
        var settings = TransferSettings()
        settings.reconnectDelays = [0.02]
        settings.firstConnectLimit = 0.2
        let lost = SftpError.connectionLost("ssh: connect to host h port 22: Network is unreachable")
        do {
            _ = try await job(.upload, ["a"], settings: settings, connect: { throw lost }).run()
            XCTFail("expected the job to give up")
        } catch let error as SftpError {
            XCTAssertEqual(error, lost)
        }
    }

    func testAFirstConnectionToAServerThatDoesNotAnswerIsNotRepeated() async throws {
        // A wrong address or a server that is down: stopping at once tells the user sooner.
        try write(Data("x".utf8), mac, "a")
        let opened = Counter()
        var settings = TransferSettings()
        settings.reconnectDelays = [0.02]
        for reason in ["ssh: connect to host h port 22: Operation timed out",
                       "ssh: connect to host h port 22: Connection refused"] {
            opened.set(0)
            do {
                _ = try await job(.upload, ["a"], settings: settings, connect: {
                    opened.add()
                    throw SftpError.connectionLost(reason)
                }).run()
                XCTFail("expected a failure")
            } catch is SftpError {}
            XCTAssertEqual(opened.value, 1, reason)
        }
    }

    func testOnlyErrorsOfTheMacsOwnNetworkCountAsAChange() {
        XCTAssertTrue(SftpError.connectionLost("ssh: connect to host h port 22: Can't assign requested address").isLocalNetworkChanging)
        XCTAssertTrue(SftpError.connectionLost("ssh: connect to host h port 22: No route to host").isLocalNetworkChanging)
        XCTAssertTrue(SftpError.connectionLost("ssh: Could not resolve hostname h: nodename nor servname provided, or not known").isLocalNetworkChanging)
        XCTAssertFalse(SftpError.connectionLost("ssh: connect to host h port 22: Connection refused").isLocalNetworkChanging)
        XCTAssertFalse(SftpError.connectionLost(nil).isLocalNetworkChanging)
        XCTAssertFalse(SftpError.rejected("Network is unreachable").isLocalNetworkChanging)
    }

    func testALoginThatIsRefusedIsNotRepeated() async throws {
        try write(Data("x".utf8), mac, "a")
        let opened = Counter()
        do {
            _ = try await job(.upload, ["a"], connect: {
                opened.add()
                if opened.value == 1 { return try await FaultyProxy.connect(Self.sftpServer!, .cutAfterRequest(SftpType.open)) }
                throw SftpError.rejected("The login failed")
            }).run()
            XCTFail("expected a failure")
        } catch let error as SftpError {
            XCTAssertEqual(error, .rejected("The login failed"))
        }
        XCTAssertEqual(opened.value, 2)
    }

    func testCredentialsAreRemovedAfterTheLogin() async throws {
        for script in ["exec \"$SERVER\"", "exit 1"] {
            let cleaned = Counter()
            let base = Self.launch(script)
            let launch = SftpLaunch(executable: base.executable, arguments: base.arguments, environment: base.environment) { cleaned.add() }
            try? await launch.connect().close()
            XCTAssertEqual(cleaned.value, 1)
        }
    }
}

// MARK: - Support

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

private final class Counter: @unchecked Sendable {
    private let box = Box(0)
    var value: Int { box.value }
    /// Returns the new value, so connections opened at the same time each get their own.
    @discardableResult
    func add() -> Int {
        var now = 0
        box.update {
            $0 += 1
            now = $0
        }
        return now
    }
    func set(_ value: Int) { box.set(value) }
}

/// Runs a real server and passes the traffic on until something goes wrong with the "network".
private enum FaultyProxy {
    enum Fault {
        case nothing
        /// Cut after this request reached the server, before its answer comes back.
        case cutAfterRequest(UInt8)
        /// Cut after this many bytes were sent to the server.
        case cutAfterSending(Int)
        /// Cut after this many bytes were received from the server.
        case cutAfterReceiving(Int)
        /// Stop passing anything on after this many bytes were sent, without an error.
        case stallAfterSending(Int)
    }

    /// `packetDelay` holds back every request, like a slow line, so a test can see several
    /// connections share the work.
    static func connect(_ server: String, _ fault: Fault, packetDelay: useconds_t = 0) async throws -> SftpConnection {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: server)
        let toServer = Pipe(), fromServer = Pipe(), toClient = Pipe(), fromClient = Pipe()
        process.standardInput = toServer
        process.standardOutput = fromServer
        try process.run()
        try? toServer.fileHandleForReading.close()
        try? fromServer.fileHandleForWriting.close()
        let cut = Counter()
        let closed = Counter()

        Thread {
            let input = fromClient.fileHandleForReading.fileDescriptor
            let output = toServer.fileHandleForWriting.fileDescriptor
            var sent = 0
            while let header = readExactly(input, 4) {
                guard let packet = readExactly(input, header.reduce(0) { $0 << 8 | Int($1) }) else { break }
                if case .cutAfterRequest(packet[0]) = fault { cut.add() }
                if packetDelay > 0 { usleep(packetDelay) }
                guard writeAll(output, header + packet) else { break }
                sent += 4 + packet.count
                if case .cutAfterSending(let limit) = fault, sent >= limit { cut.add() }
                if case .stallAfterSending(let limit) = fault, sent >= limit {
                    while closed.value == 0 { usleep(10_000) }
                }
                if cut.value > 0 || closed.value > 0 { break }
            }
            // With its input closed, the server finishes the requests it has and exits.
            try? toServer.fileHandleForWriting.close()
            process.waitUntilExit()
            try? fromClient.fileHandleForReading.close()
        }.start()
        Thread {
            let input = fromServer.fileHandleForReading.fileDescriptor
            let output = toClient.fileHandleForWriting.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var received = 0
            while true {
                let count = read(input, &buffer, buffer.count)
                if count <= 0 { break }
                received += count
                if case .cutAfterReceiving(let limit) = fault, received >= limit { break }
                if cut.value == 0, !writeAll(output, Array(buffer[..<count])) { break }
            }
            process.terminate()
            try? toClient.fileHandleForWriting.close()
        }.start()

        let connection = SftpConnection(
            readFD: dup(toClient.fileHandleForReading.fileDescriptor),
            writeFD: dup(fromClient.fileHandleForWriting.fileDescriptor),
            onClose: { closed.add() }
        )
        try? toClient.fileHandleForReading.close()
        try? fromClient.fileHandleForWriting.close()
        try await connection.handshake()
        return connection
    }

    private static func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let got = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress! + done, count - done) }
            if got <= 0 { return nil }
            done += got
        }
        return bytes
    }

    private static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var done = 0
        while done < bytes.count {
            let wrote = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + done, bytes.count - done) }
            if wrote <= 0 { return false }
            done += wrote
        }
        return true
    }
}

/// A file side with a fixed tree, for planning. Names that end in `/` are folders.
private struct ListedFiles: WritableFileSide {
    let tree: [String: [String]]
    var ignoresCase = false

    private static func info(_ isFolder: Bool) -> FileInfo {
        FileInfo(kind: isFolder ? .directory : .file, size: 1, modified: 1, permissions: 0o644)
    }

    func list(_ directory: TransferPath) async throws -> [DirectoryEntry] {
        (tree[directory.display] ?? []).map { name in
            DirectoryEntry(name: Array((name.hasSuffix("/") ? String(name.dropLast()) : name).utf8), info: Self.info(name.hasSuffix("/")))
        }
    }

    func info(_ path: TransferPath, followLinks: Bool) async throws -> FileInfo? { Self.info(tree[path.display] != nil) }
    func realPath(_ path: TransferPath) async throws -> TransferPath { path }
    func ignoresCase(in directory: TransferPath) -> Bool { ignoresCase }
    func storedName(_ name: [UInt8]) -> [UInt8] { name }
    func makeDirectory(_ path: TransferPath, permissions: UInt32) async throws { throw CancellationError() }
    func remove(_ path: TransferPath) async throws { throw CancellationError() }
    func move(_ path: TransferPath, to destination: TransferPath, replacing: Bool) async throws { throw CancellationError() }
    func openForReading(_ path: TransferPath) async throws -> any OpenFile { throw CancellationError() }
    func openForWriting(_ path: TransferPath, resuming: Bool) async throws -> any OpenFile { throw CancellationError() }
}
