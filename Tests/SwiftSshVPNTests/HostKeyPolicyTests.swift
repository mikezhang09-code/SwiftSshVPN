import XCTest
import CryptoKit
@testable import SwiftSshVPN

final class HostKeyPolicyTests: XCTestCase {
    func testKnownHostAlwaysUsesStrictChecking() {
        for hasJump in [true, false] {
            for fallback in [true, false] {
                XCTAssertEqual(
                    HostKeyPolicy.decide(
                        isTargetKnown: true,
                        hasProxyJump: hasJump,
                        fallbackCanAuthenticate: fallback,
                        alreadyVerifiedThisSession: false
                    ),
                    .start(.strict),
                    "known host must never be re-trusted on first use (jump=\(hasJump) fallback=\(fallback))"
                )
            }
        }
    }

    /// The CSSH fallback verified and persisted the key before handing off to OpenSSH; the
    /// handoff previously passed accept-new, which let OpenSSH record a different key.
    func testAlreadyVerifiedSessionUsesStrictChecking() {
        XCTAssertEqual(
            HostKeyPolicy.decide(
                isTargetKnown: false,
                hasProxyJump: false,
                fallbackCanAuthenticate: true,
                alreadyVerifiedThisSession: true
            ),
            .start(.strict)
        )
        XCTAssertEqual(
            HostKeyPolicy.decide(
                isTargetKnown: false,
                hasProxyJump: true,
                fallbackCanAuthenticate: false,
                alreadyVerifiedThisSession: true
            ),
            .start(.strict),
            "a verified key must win over the jump-host exemption"
        )
    }

    /// Agent and FIDO profiles cannot authenticate through the libssh2 fallback, so the app
    /// scans the key itself and prompts. Previously these silently got accept-new.
    func testUnknownHostWithAgentOrFidoAuthRequiresScanAndApproval() {
        XCTAssertEqual(
            HostKeyPolicy.decide(
                isTargetKnown: false,
                hasProxyJump: false,
                fallbackCanAuthenticate: false,
                alreadyVerifiedThisSession: false
            ),
            .scanAndApprove
        )
    }

    func testUnknownHostWithUsableFallbackDefersToItsPrompt() {
        XCTAssertEqual(
            HostKeyPolicy.decide(
                isTargetKnown: false,
                hasProxyJump: false,
                fallbackCanAuthenticate: true,
                alreadyVerifiedThisSession: false
            ),
            .deferToFallbackPrompt
        )
    }

    /// Through a jump host the app can neither scan the target nor reach it with the fallback,
    /// so first-use trust remains the only option. OpenSSH still verifies the jump host itself.
    func testUnknownHostBehindProxyJumpFallsBackToFirstUseTrust() {
        XCTAssertEqual(
            HostKeyPolicy.decide(
                isTargetKnown: false,
                hasProxyJump: true,
                fallbackCanAuthenticate: false,
                alreadyVerifiedThisSession: false
            ),
            .start(.acceptNew)
        )
        XCTAssertEqual(
            HostKeyPolicy.decide(
                isTargetKnown: false,
                hasProxyJump: true,
                fallbackCanAuthenticate: true,
                alreadyVerifiedThisSession: false
            ),
            .start(.acceptNew)
        )
    }

    func testNoDecisionPathSilentlyAcceptsADirectlyReachableUnknownHost() {
        // Exhaustive sweep: accept-new may only appear when a jump host is involved.
        for isKnown in [true, false] {
            for hasJump in [true, false] {
                for fallback in [true, false] {
                    for verified in [true, false] {
                        let decision = HostKeyPolicy.decide(
                            isTargetKnown: isKnown,
                            hasProxyJump: hasJump,
                            fallbackCanAuthenticate: fallback,
                            alreadyVerifiedThisSession: verified
                        )
                        if decision == .start(.acceptNew) {
                            XCTAssertTrue(
                                hasJump && !isKnown && !verified,
                                "accept-new leaked into known=\(isKnown) jump=\(hasJump) fallback=\(fallback) verified=\(verified)"
                            )
                        }
                    }
                }
            }
        }
    }

    func testHostKeyCheckingRendersOpenSshValues() {
        XCTAssertEqual(HostKeyChecking.strict.rawValue, "yes")
        XCTAssertEqual(HostKeyChecking.acceptNew.rawValue, "accept-new")
    }

    // MARK: - Scanner

    /// Builds a syntactically valid key blob and its expected OpenSSH fingerprint.
    private func makeKeyBlob(seed: UInt8) -> (base64: String, fingerprint: String) {
        var blob = Data([0x00, 0x00, 0x00, 0x0b])
        blob.append(contentsOf: Array("ssh-ed25519".utf8))
        blob.append(contentsOf: [0x00, 0x00, 0x00, 0x20])
        blob.append(Data(repeating: seed, count: 32))
        let base64 = blob.base64EncodedString()
        let expected = "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        return (base64, expected)
    }

    func testFingerprintMatchesOpenSshFormat() {
        let key = makeKeyBlob(seed: 0x41)
        XCTAssertEqual(HostKeyScanner.fingerprint(forBase64Key: key.base64), key.fingerprint)
        // OpenSSH strips base64 padding from the digest.
        XCTAssertFalse(HostKeyScanner.fingerprint(forBase64Key: key.base64)?.hasSuffix("=") ?? true)

        XCTAssertNil(HostKeyScanner.fingerprint(forBase64Key: ""))
        XCTAssertNil(HostKeyScanner.fingerprint(forBase64Key: "not base64 at all !!"))
    }

    func testParseKeyscanPrefersStrongestKeyType() {
        let ed = makeKeyBlob(seed: 0x01)
        let rsa = makeKeyBlob(seed: 0x02)
        let output = """
        # vps.example.com:22 SSH-2.0-OpenSSH_9.6
        vps.example.com ssh-rsa \(rsa.base64)
        vps.example.com ssh-ed25519 \(ed.base64)
        """

        let scanned = HostKeyScanner.parseKeyscanOutput(output)
        XCTAssertEqual(scanned?.keyType, "ssh-ed25519")
        XCTAssertEqual(scanned?.fingerprint, ed.fingerprint)
        XCTAssertEqual(scanned?.knownHostsLine, "vps.example.com ssh-ed25519 \(ed.base64)")
    }

    func testParseKeyscanKeepsNonDefaultPortHostFormat() {
        let key = makeKeyBlob(seed: 0x07)
        let output = "[vps.example.com]:2222 ssh-ed25519 \(key.base64)\n"
        let scanned = HostKeyScanner.parseKeyscanOutput(output)
        XCTAssertEqual(
            scanned?.knownHostsLine,
            "[vps.example.com]:2222 ssh-ed25519 \(key.base64)",
            "the bracketed host:port form must be preserved for known_hosts lookups"
        )
    }

    func testParseKeyscanRejectsUnusableOutput() {
        XCTAssertNil(HostKeyScanner.parseKeyscanOutput(""))
        XCTAssertNil(HostKeyScanner.parseKeyscanOutput("# only a comment\n"))
        XCTAssertNil(HostKeyScanner.parseKeyscanOutput("host ssh-ed25519\n"), "a truncated line has no key")
        XCTAssertNil(
            HostKeyScanner.parseKeyscanOutput("host ssh-dss \(makeKeyBlob(seed: 3).base64)\n"),
            "key types outside the preference list must be ignored"
        )
        XCTAssertNil(HostKeyScanner.parseKeyscanOutput("host ssh-ed25519 %%%not-base64%%%\n"))
    }

    func testPersistAppendsOnceAndKeepsExistingEntries() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hostkey-\(UUID().uuidString)", isDirectory: true)
        let path = dir.appendingPathComponent("nested").appendingPathComponent("known_hosts").path
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let line = "vps.example.com ssh-ed25519 \(makeKeyBlob(seed: 0x09).base64)"
        // Parent directories are created on demand.
        try HostKeyScanner.persist(knownHostsLine: line, to: path)
        try HostKeyScanner.persist(knownHostsLine: line, to: path)

        let contents = try String(contentsOfFile: path, encoding: .utf8)
        let matching = contents.split(separator: "\n").filter { $0 == line }
        XCTAssertEqual(matching.count, 1, "re-approving the same key must not duplicate the entry")
        XCTAssertTrue(contents.hasSuffix("\n"))

        // A second, different host is appended without disturbing the first.
        let other = "other.example.com ssh-ed25519 \(makeKeyBlob(seed: 0x0a).base64)"
        try HostKeyScanner.persist(knownHostsLine: other, to: path)
        let updated = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(updated.contains(line))
        XCTAssertTrue(updated.contains(other))
        XCTAssertEqual(updated.split(separator: "\n").count, 2)
    }

    func testPersistRepairsFileMissingItsTrailingNewline() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hostkey-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("known_hosts").path

        try "existing.example.com ssh-rsa AAAA".write(toFile: path, atomically: true, encoding: .utf8)
        let line = "vps.example.com ssh-ed25519 \(makeKeyBlob(seed: 0x0b).base64)"
        try HostKeyScanner.persist(knownHostsLine: line, to: path)

        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(lines, ["existing.example.com ssh-rsa AAAA", line])
    }
}
