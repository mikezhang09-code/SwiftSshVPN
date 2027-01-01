import XCTest
@testable import SwiftSshVPN

final class ProfileTransferTests: XCTestCase {
    private let key = "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"

    private func profile(_ name: String, host: String, port: Int = 22, jump: String = "") -> VPNProfile {
        var p = VPNProfile()
        p.name = name
        p.hostname = host
        p.port = port
        p.username = "ubuntu"
        p.privateKeyPath = "/keys/\(name)"
        p.jumpHost = jump
        return p
    }

    private func knownHostsFile(_ text: String) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kh-\(UUID().uuidString)")
        try text.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.path
    }

    func testAnExportHoldsTheProfilesAndTheirHostKeysOnly() throws {
        let file = try knownHostsFile("""
        a.example ssh-ed25519 \(key)
        [b.example]:2222 ssh-ed25519 \(key)
        bastion,198.51.100.1 ssh-ed25519 \(key)
        other.example ssh-ed25519 \(key)
        |1|hashed= ssh-ed25519 \(key)
        @cert-authority *.example ssh-ed25519 \(key)
        """)
        let profiles = [profile("a", host: "a.example"), profile("b", host: "B.example", port: 2222, jump: "bastion")]
        let data = try ProfileTransfer.export(profiles, knownHostsFiles: [file, "/does/not/exist"], build: "abc", now: Date(timeIntervalSince1970: 0))
        let read = try ProfileTransfer.read(data)
        XCTAssertEqual(read.format, "swiftsshvpn-profiles")
        XCTAssertEqual(read.build, "abc")
        XCTAssertEqual(read.profiles.map(\.name), ["a", "b"])
        XCTAssertEqual(read.profiles[1].jumpHost, "bastion")
        XCTAssertEqual(read.knownHosts, [
            "a.example ssh-ed25519 \(key)",
            "[b.example]:2222 ssh-ed25519 \(key)",
            "bastion,198.51.100.1 ssh-ed25519 \(key)",
        ])
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("password\""), "no secrets are exported")
    }

    func testABareProfileListCanBeImported() throws {
        let data = try JSONEncoder().encode([profile("a", host: "a.example")])
        XCTAssertEqual(try ProfileTransfer.read(data).profiles.map(\.name), ["a"])
    }

    func testOtherFilesAreRefused() {
        XCTAssertThrowsError(try ProfileTransfer.read(Data("{}".utf8)))
        XCTAssertThrowsError(try ProfileTransfer.read(Data("[]".utf8))) { XCTAssertEqual($0 as? ProfileTransferError, .noProfiles) }
        var newer = ProfileExportFile(profiles: [profile("a", host: "a")])
        newer.version = 99
        XCTAssertThrowsError(try ProfileTransfer.read(JSONEncoder().encode(newer))) {
            XCTAssertEqual($0 as? ProfileTransferError, .newerVersion(99))
        }
        var wrong = ProfileExportFile(profiles: [profile("a", host: "a")])
        wrong.format = "something-else"
        XCTAssertThrowsError(try ProfileTransfer.read(JSONEncoder().encode(wrong)))
    }

    func testImportPolicies() {
        let existing = [profile("A1", host: "old.example"), profile("e2", host: "e2.example")]
        let file = ProfileExportFile(profiles: [profile("a1", host: "new.example"), profile("vultr", host: "v.example")])

        let skip = ProfileTransfer.plan(file, into: existing, policy: .skip, existingKnownHosts: "", fileExists: { _ in true })
        XCTAssertEqual(skip.profiles.map(\.name), ["A1", "e2", "vultr"])
        XCTAssertEqual(skip.profiles[0].hostname, "old.example")
        XCTAssertEqual(skip.added, ["vultr"])
        XCTAssertEqual(skip.skipped, ["a1"])

        let replace = ProfileTransfer.plan(file, into: existing, policy: .replace, existingKnownHosts: "", fileExists: { _ in true })
        XCTAssertEqual(replace.profiles.map(\.hostname), ["new.example", "e2.example", "v.example"])
        XCTAssertEqual(replace.profiles[0].id, existing[0].id, "a replaced profile keeps its id, and so its saved password")
        XCTAssertEqual(replace.replaced, ["a1"])

        let both = ProfileTransfer.plan(file, into: existing, policy: .keepBoth, existingKnownHosts: "", fileExists: { _ in true })
        XCTAssertEqual(both.profiles.map(\.name), ["A1", "e2", "a1 (2)", "vultr"])
        XCTAssertEqual(Set(both.profiles.map(\.id)).count, 4)
    }

    func testAnImportedIdThatIsTakenIsReplaced() {
        let existing = [profile("a", host: "a")]
        var incoming = profile("b", host: "b")
        incoming.id = existing[0].id
        let plan = ProfileTransfer.plan(ProfileExportFile(profiles: [incoming]), into: existing, policy: .skip,
                                        existingKnownHosts: "", fileExists: { _ in true })
        XCTAssertEqual(Set(plan.profiles.map(\.id)).count, 2)
    }

    func testOnlyNewPlainHostKeysAreAdded() {
        var file = ProfileExportFile(profiles: [profile("a", host: "a")])
        file.knownHosts = [
            "a ssh-ed25519 \(key)",
            "b ssh-ed25519 \(key)",
            "b ssh-ed25519 \(key)",
            "@cert-authority * ssh-ed25519 \(key)",
            "* ssh-ed25519 \(key)",
            "c not-a-key-type \(key)",
            "d ssh-ed25519 !!!",
        ]
        let plan = ProfileTransfer.plan(file, into: [], policy: .skip, existingKnownHosts: "a ssh-ed25519 \(key)\n",
                                        fileExists: { _ in true })
        XCTAssertEqual(plan.newKnownHosts, ["b ssh-ed25519 \(key)"])
    }

    func testWarningsNameWhatToFixByHand() {
        var password = profile("pw", host: "p")
        password.authMode = .password
        let plan = ProfileTransfer.plan(
            ProfileExportFile(profiles: [profile("k", host: "k"), password]),
            into: [], policy: .skip, existingKnownHosts: "", fileExists: { _ in false }
        )
        XCTAssertTrue(plan.warnings.contains { $0.hasPrefix("k: the key /keys/k is not on this Mac") })
        XCTAssertTrue(plan.warnings.contains { $0.hasPrefix("pw: passwords are not exported") })
        XCTAssertEqual(plan.summary, "2 added")
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testAFolderImportsEveryExportInIt() throws {
        let dir = try folder()
        var first = ProfileExportFile(profiles: [profile("b", host: "b")])
        first.knownHosts = ["b ssh-ed25519 \(key)"]
        try JSONEncoder().encode(first).write(to: dir.appendingPathComponent("2-second.json"))
        // No .json ending: the contents decide.
        try JSONEncoder().encode(ProfileExportFile(profiles: [profile("a", host: "a")])).write(to: dir.appendingPathComponent("1-first.export"))
        try Data("not json".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        try JSONEncoder().encode(ProfileExportFile(profiles: [profile("hidden", host: "h")])).write(to: dir.appendingPathComponent(".hidden.json"))
        let sub = dir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try JSONEncoder().encode(ProfileExportFile(profiles: [profile("deeper", host: "d")])).write(to: sub.appendingPathComponent("x.json"))

        let (file, passedOver) = try ProfileTransfer.readAll([dir])
        XCTAssertEqual(file.profiles.map(\.name), ["a", "b"], "in name order; hidden files and subfolders left out")
        XCTAssertEqual(file.knownHosts, ["b ssh-ed25519 \(key)"])
        XCTAssertEqual(passedOver, ["notes.txt"])
    }

    func testSeveralFilesAndFolders() throws {
        let one = try folder(), two = try folder()
        try JSONEncoder().encode(ProfileExportFile(profiles: [profile("a", host: "a")])).write(to: one.appendingPathComponent("a.json"))
        try JSONEncoder().encode([profile("b", host: "b")]).write(to: two.appendingPathComponent("profiles.json"))
        let (file, _) = try ProfileTransfer.readAll([one.appendingPathComponent("a.json"), two])
        XCTAssertEqual(file.profiles.map(\.name), ["a", "b"])
    }

    func testAChosenFileThatIsNotAnExportIsAnError() throws {
        let dir = try folder()
        let junk = dir.appendingPathComponent("junk.json")
        try Data("{}".utf8).write(to: junk)
        XCTAssertThrowsError(try ProfileTransfer.readAll([junk]))
        XCTAssertThrowsError(try ProfileTransfer.readAll([dir.appendingPathComponent("gone.json")])) {
            XCTAssertEqual($0 as? ProfileTransferError, .missing(dir.appendingPathComponent("gone.json").path))
        }
        let empty = try folder()
        XCTAssertThrowsError(try ProfileTransfer.readAll([empty])) {
            XCTAssertEqual($0 as? ProfileTransferError, .noExportIn(empty.lastPathComponent))
        }
    }

    func testTheSameNameTwiceInOneFileCountsOnce() {
        let file = ProfileExportFile(profiles: [profile("x", host: "1"), profile("X", host: "2")])
        let plan = ProfileTransfer.plan(file, into: [], policy: .replace, existingKnownHosts: "", fileExists: { _ in true })
        XCTAssertEqual(plan.profiles.map(\.hostname), ["1"])
        XCTAssertEqual(plan.skipped, ["X"])
    }
}
