import XCTest
@testable import SwiftSshVPN

final class JumpHostTests: XCTestCase {
    private func profile(
        host: String = "10.0.0.5", port: Int = 22, user: String = "vps",
        key: String = "/keys/vps", jumpHost: String = "", jumpPort: Int = 0,
        jumpUser: String = "", jumpKey: String = "", proxyJump: String = ""
    ) -> VPNProfile {
        var p = VPNProfile()
        p.name = "test"
        p.hostname = host
        p.port = port
        p.username = user
        p.authMode = .sshKey
        p.privateKeyPath = key
        p.jumpHost = jumpHost
        p.jumpPort = jumpPort
        p.jumpUser = jumpUser
        p.jumpKeyPath = jumpKey
        p.proxyJump = proxyJump
        return p
    }

    // MARK: - Settings and first hop

    func testAProfileWithoutAJumpHostIsUnchanged() {
        let p = profile()
        XCTAssertFalse(p.hasJumpHost)
        XCTAssertNil(JumpHost.structured(p))
        XCTAssertTrue(JumpHost.firstHop(of: p) == ("10.0.0.5", 22))
        XCTAssertEqual(JumpHost.sshArguments(for: p, hop: .init(), knownHostsFiles: ["/k"], keepalive: .default), [])
        XCTAssertNil(JumpHost.validationError(p))
    }

    func testJumpDefaultsComeFromTheVps() {
        let p = profile(jumpHost: "bastion.example")
        XCTAssertEqual(JumpHost.structured(p), JumpEndpoint(host: "bastion.example", port: 22, user: "vps", keyPath: "/keys/vps"))
        XCTAssertTrue(JumpHost.firstHop(of: p) == ("bastion.example", 22))
        let own = profile(jumpHost: "bastion.example", jumpPort: 2222, jumpUser: "jump", jumpKey: "/keys/jump")
        XCTAssertEqual(JumpHost.structured(own), JumpEndpoint(host: "bastion.example", port: 2222, user: "jump", keyPath: "/keys/jump"))
        XCTAssertTrue(JumpHost.firstHop(of: own) == ("bastion.example", 2222))
    }

    func testThePasswordProfilesJumpHostUsesNoVpsKey() {
        var p = profile(jumpHost: "bastion.example")
        p.authMode = .password
        XCTAssertNil(JumpHost.structured(p)?.keyPath)
    }

    func testTheFirstHopOfAJumpTextIsItsFirstElement() {
        XCTAssertTrue(JumpHost.firstHop(of: profile(proxyJump: "a@198.51.100.7:2200,b")) == ("198.51.100.7", 2200))
        XCTAssertTrue(JumpHost.firstHop(of: profile(proxyJump: "bastion")) == ("bastion", 22))
        XCTAssertTrue(JumpHost.firstHop(of: profile(proxyJump: "[2001:db8::1]:2222")) == ("2001:db8::1", 2222))
        XCTAssertTrue(JumpHost.firstHop(of: profile(proxyJump: "ssh://u@h:23")) == ("h", 23))
    }

    func testHopParsing() {
        XCTAssertEqual(JumpHost.parseHop("u@h:2022"), JumpEndpoint(host: "h", port: 2022, user: "u", keyPath: nil))
        XCTAssertEqual(JumpHost.parseHop("[2001:db8::1]"), JumpEndpoint(host: "2001:db8::1", port: 22, user: nil, keyPath: nil))
        XCTAssertNil(JumpHost.parseHop("h:0"))
        XCTAssertNil(JumpHost.parseHop("h:notaport"))
        XCTAssertNil(JumpHost.parseHop("[2001:db8::1"))
        XCTAssertNil(JumpHost.parseHop(""))
    }

    func testValidation() {
        XCTAssertNotNil(JumpHost.validationError(profile(jumpHost: "-oProxyCommand=x")))
        XCTAssertNotNil(JumpHost.validationError(profile(jumpHost: "a b")))
        XCTAssertNotNil(JumpHost.validationError(profile(jumpHost: "u@h")))
        XCTAssertNotNil(JumpHost.validationError(profile(jumpHost: "h", jumpUser: "-l")))
        XCTAssertNotNil(JumpHost.validationError(profile(jumpHost: "h", jumpPort: 70000)))
        XCTAssertNotNil(JumpHost.validationError(profile(host: "Box", jumpHost: "box")), "the VPS itself")
        XCTAssertNil(JumpHost.validationError(profile(host: "box", jumpHost: "box", jumpPort: 2222)), "another port on the same machine")
        XCTAssertNotNil(JumpHost.validationError(profile(jumpHost: "h", proxyJump: "h2")), "both kinds")
        XCTAssertNotNil(JumpHost.validationError(profile(proxyJump: "-J")))
        XCTAssertNotNil(JumpHost.validationError(profile(proxyJump: "a, b")))
        XCTAssertNotNil(JumpHost.validationError(profile(jumpUser: "orphan")), "user without a host")
        XCTAssertNil(JumpHost.validationError(profile(proxyJump: "a,b@c:2222")))
        XCTAssertNil(JumpHost.validationError(profile(jumpHost: "198.51.100.9", jumpPort: 2222, jumpUser: "jump")))
    }

    func testFreeTextIsPassedAsDashJ() {
        let p = profile(proxyJump: "a,b")
        XCTAssertEqual(JumpHost.sshArguments(for: p, hop: .init(), knownHostsFiles: [], keepalive: .default), ["-J", "a,b"])
    }

    // MARK: - ProxyCommand

    private func command(_ p: VPNProfile, _ hop: JumpHost.HopSettings = .init(), files: [String] = ["/app/known_hosts", "/home/u/.ssh/known_hosts"]) -> String {
        let args = JumpHost.sshArguments(for: p, hop: hop, knownHostsFiles: files, keepalive: SshKeepaliveSettings(intervalSeconds: 10, countMax: 3))
        XCTAssertEqual(args.count, 2)
        XCTAssertEqual(args.first, "-o")
        XCTAssertTrue(args[1].hasPrefix("ProxyCommand="))
        return String(args[1].dropFirst("ProxyCommand=".count))
    }

    func testTheHopGetsTheAppsSecurityOptions() {
        let cmd = command(profile(jumpHost: "bastion", jumpPort: 2222, jumpUser: "jump", jumpKey: "/keys/jump"))
        for part in [
            "'/usr/bin/env' '-u' 'SSH_ASKPASS'", "'/usr/bin/ssh' '-T' '-a' '-x'",
            "'StrictHostKeyChecking=yes'", "'BatchMode=yes'", "'IdentitiesOnly=yes'",
            "'PasswordAuthentication=no'", "'KbdInteractiveAuthentication=no'", "'ControlPath=none'",
            "'PermitLocalCommand=no'", "'ServerAliveInterval=10'", "'ServerAliveCountMax=3'",
            "'UserKnownHostsFile=\"/app/known_hosts\" \"/home/u/.ssh/known_hosts\"'",
            "'-i' '/keys/jump'", "'-p' '2222'", "'-l' 'jump'", "-W '[%h]:%p' -- 'bastion'",
        ] {
            XCTAssertTrue(cmd.contains(part), "missing \(part) in \(cmd)")
        }
    }

    func testTheHopMayUseThePasswordHelperOnlyWithTheVpsKey() {
        let cmd = command(profile(jumpHost: "bastion"), .init(hostKeyChecking: .acceptNew, mayUseAskpass: true))
        XCTAssertFalse(cmd.contains("/usr/bin/env"))
        XCTAssertFalse(cmd.contains("BatchMode=yes"))
        XCTAssertTrue(cmd.contains("'StrictHostKeyChecking=accept-new'"))
        XCTAssertTrue(cmd.contains("'PasswordAuthentication=no'"), "the helper may only be asked for the key's passphrase")

        var withPassphrase = profile(jumpHost: "bastion")
        XCTAssertTrue(VPNManager.jumpMayUseAskpass(profile: withPassphrase, vpsKeyPath: "/keys/vps", secret: "pp"))
        XCTAssertFalse(VPNManager.jumpMayUseAskpass(profile: withPassphrase, vpsKeyPath: "/keys/vps", secret: nil))
        withPassphrase.jumpKeyPath = "/keys/other"
        XCTAssertFalse(VPNManager.jumpMayUseAskpass(profile: withPassphrase, vpsKeyPath: "/keys/vps", secret: "pp"))
        var password = profile(jumpHost: "bastion")
        password.authMode = .password
        XCTAssertFalse(VPNManager.jumpMayUseAskpass(profile: password, vpsKeyPath: nil, secret: "pw"))
    }

    func testAPinnedAddressGoesToTheHop() {
        let cmd = command(profile(jumpHost: "bastion.example", jumpPort: 2222), .init(dialAddress: "198.51.100.4"))
        XCTAssertTrue(cmd.contains("'HostName=198.51.100.4'"))
        XCTAssertTrue(cmd.contains("'HostKeyAlias=[bastion.example]:2222'"))
    }

    /// OpenSSH expands % tokens in the command, then runs it with a shell: every argument must
    /// arrive whole, with the target filled in only in -W.
    func testTheCommandSurvivesTheShell() throws {
        let key = "/tmp/it's a 100% key"
        var cmd = command(profile(jumpHost: "bastion", jumpKey: key), files: ["/tmp/known hosts"])
        // What OpenSSH does before running it: %h and %p filled in, %% to %.
        cmd = cmd.replacingOccurrences(of: "[%h]:%p", with: "[10.0.0.5]:22").replacingOccurrences(of: "%%", with: "%")
        XCTAssertFalse(cmd.contains("%h"))
        let printed = cmd.replacingOccurrences(of: "'/usr/bin/env' ", with: "'/usr/bin/printf' '%s\\n' ")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", printed]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        process.waitUntilExit()
        let lines = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertTrue(lines.contains(key), "\(lines)")
        XCTAssertTrue(lines.contains("UserKnownHostsFile=\"/tmp/known hosts\""), "\(lines)")
        XCTAssertTrue(lines.contains("[10.0.0.5]:22"), "\(lines)")
        XCTAssertEqual(lines.suffix(2).first, "bastion")
    }

    // MARK: - Password helper

    private func askpass(_ prompt: String, deny: [String]) throws -> (Int32, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("askpass-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var env: [String: String] = [:]
        let created = try OpenSshTunnelProcess.createAskpassEnv(secret: "s3cret", env: &env, denyHosts: deny)
        defer { try? FileManager.default.removeItem(at: created) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: env["SSH_ASKPASS"]!)
        process.arguments = [prompt]
        process.environment = env
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    func testThePasswordHelperNeverAnswersAJumpHost() throws {
        XCTAssertEqual(try askpass("vps@10.0.0.5's password: ", deny: ["bastion"]).1, "s3cret\n")
        XCTAssertEqual(try askpass("Enter passphrase for key '/keys/vps': ", deny: ["bastion"]).1, "s3cret\n")
        XCTAssertEqual(try askpass("jump@bastion's password: ", deny: ["bastion"]).0, 1)
        XCTAssertEqual(try askpass("(jump@Bastion) Password:", deny: ["bastion"]).0, 1)
        XCTAssertEqual(try askpass("Are you sure you want to continue connecting (yes/no/[fingerprint])?", deny: []).0, 1)
    }

    func testTheVpsItselfIsNeverDenied() {
        let p = profile(host: "box", proxyJump: "box:2222,other")
        XCTAssertEqual(VPNManager.askpassDenyHosts(for: p), ["other"])
    }

    // MARK: - Saving

    func testJumpFieldsAreSavedOnlyWhenSet() throws {
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile())) as! [String: Any]
        XCTAssertNil(plain["jumpHost"])
        XCTAssertNil(plain["jumpPort"])
        let p = profile(jumpHost: "bastion", jumpPort: 2222, jumpUser: "j", jumpKey: "/k")
        let back = try JSONDecoder().decode(VPNProfile.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back.jumpHost, "bastion")
        XCTAssertEqual(back.jumpPort, 2222)
        XCTAssertEqual(back.jumpUser, "j")
        XCTAssertEqual(back.jumpKeyPath, "/k")
    }
}
