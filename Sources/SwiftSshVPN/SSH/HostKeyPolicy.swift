import Foundation
import CryptoKit

/// Value passed to OpenSSH's `StrictHostKeyChecking`.
enum HostKeyChecking: String, Equatable, Sendable {
    /// Refuse to connect unless the host key is already trusted.
    case strict = "yes"
    /// Trust on first use. Only reachable where the app can neither scan the key nor prompt,
    /// which today means a connection made through a `ProxyJump`.
    case acceptNew = "accept-new"
}

/// Single trust decision shared by every connection path, so OpenSSH, the CSSH fallback and
/// jump-host connections cannot disagree about when a new host key may be accepted.
enum HostKeyPolicy {
    enum Decision: Equatable, Sendable {
        /// Host key is already trusted (or was just approved); start OpenSSH with this setting.
        case start(HostKeyChecking)
        /// Unknown host that the app can verify on its own: scan the key, show the fingerprint
        /// prompt, persist on approval, then connect with strict checking.
        case scanAndApprove
        /// Unknown host where the libssh2/CSSH fallback can authenticate; let its existing
        /// handshake-time fingerprint prompt establish trust.
        case deferToFallbackPrompt
    }

    /// - Parameters:
    ///   - isTargetKnown: the target already appears in one of the known-hosts files.
    ///   - hasProxyJump: the connection is made through `-J`, so neither `ssh-keyscan` nor the
    ///     fallback transport can reach the target directly.
    ///   - fallbackCanAuthenticate: the libssh2 fallback has credentials it can actually use
    ///     (a password, or a passphrase-free/unlockable key file). Agent and FIDO authentication
    ///     cannot be performed by the fallback.
    ///   - alreadyVerifiedThisSession: the fallback already completed a host-key check for this
    ///     target and persisted the key.
    static func decide(
        isTargetKnown: Bool,
        hasProxyJump: Bool,
        fallbackCanAuthenticate: Bool,
        alreadyVerifiedThisSession: Bool
    ) -> Decision {
        if alreadyVerifiedThisSession || isTargetKnown {
            return .start(.strict)
        }
        if hasProxyJump {
            // The target is only reachable through the jump host, so the app cannot obtain its
            // key to show the user. OpenSSH still verifies the jump host against known_hosts.
            return .start(.acceptNew)
        }
        if fallbackCanAuthenticate {
            return .deferToFallbackPrompt
        }
        return .scanAndApprove
    }
}

/// One host key retrieved by `ssh-keyscan`.
struct ScannedHostKey: Equatable, Sendable {
    /// Line in `known_hosts` format, exactly as emitted by `ssh-keyscan`.
    let knownHostsLine: String
    let keyType: String
    /// `SHA256:...` fingerprint in the form OpenSSH displays.
    let fingerprint: String
}

/// Retrieves a host's public key so the app can show its fingerprint before trusting it,
/// rather than letting OpenSSH silently record it via `accept-new`.
enum HostKeyScanner {
    /// Preference order; the strongest key type available is shown to the user.
    static let keyTypePreference = ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa"]

    /// OpenSSH-style fingerprint: SHA-256 over the raw key blob, base64 without padding.
    static func fingerprint(forBase64Key base64: String) -> String? {
        guard let blob = Data(base64Encoded: base64), !blob.isEmpty else { return nil }
        let digest = SHA256.hash(data: blob)
        let encoded = Data(digest).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        return "SHA256:\(encoded)"
    }

    /// Picks the strongest usable key from `ssh-keyscan` output.
    static func parseKeyscanOutput(_ output: String) -> ScannedHostKey? {
        var found: [String: ScannedHostKey] = [:]
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard fields.count >= 3 else { continue }
            let keyType = fields[1]
            guard keyTypePreference.contains(keyType),
                  let fp = fingerprint(forBase64Key: fields[2]),
                  found[keyType] == nil else {
                continue
            }
            found[keyType] = ScannedHostKey(knownHostsLine: line, keyType: keyType, fingerprint: fp)
        }
        for preferred in keyTypePreference {
            if let match = found[preferred] { return match }
        }
        return nil
    }

    /// Runs `ssh-keyscan` against `hostname`. Returns `nil` when the tool is unavailable, times
    /// out, or returns nothing usable — callers must treat that as "could not verify".
    static func scan(hostname: String, port: Int, timeoutSeconds: Double = 10.0) async -> ScannedHostKey? {
        let executable = "/usr/bin/ssh-keyscan"
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }

        return await withCheckedContinuation { (cont: CheckedContinuation<ScannedHostKey?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = ["-T", "\(Int(timeoutSeconds.rounded()))", "-p", "\(port)", hostname]
                let outPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = FileHandle.nullDevice
                proc.standardInput = FileHandle.nullDevice

                do {
                    try proc.run()
                } catch {
                    cont.resume(returning: nil)
                    return
                }

                // ssh-keyscan honours -T, but guard against it hanging regardless.
                let killer = DispatchWorkItem {
                    if proc.isRunning { proc.terminate() }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds + 5, execute: killer)

                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                killer.cancel()

                guard proc.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else {
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: parseKeyscanOutput(text))
            }
        }
    }

    /// Appends `line` to `path` unless an identical entry is already present.
    static func persist(knownHostsLine line: String, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let existing = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        let alreadyPresent = existing
            .split(separator: "\n")
            .contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == line }
        guard !alreadyPresent else { return }

        let updated = existing.isEmpty
            ? line + "\n"
            : (existing.hasSuffix("\n") ? existing + line + "\n" : existing + "\n" + line + "\n")
        try updated.write(toFile: path, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }
}
