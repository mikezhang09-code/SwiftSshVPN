import Foundation

enum SshKeyDiscovery {
    static var sshDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
    }

    static var userKnownHostsPath: String {
        sshDirectory.appendingPathComponent("known_hosts").path
    }

    static var onePasswordAgentSocketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock")
            .path
    }

    /// Returns a usable SSH agent socket from `SSH_AUTH_SOCK` or 1Password SSH Agent if present.
    static func detectedAgentSocket() -> String? {
        if let envSock = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"],
           !envSock.isEmpty,
           FileManager.default.fileExists(atPath: envSock) {
            return envSock
        }
        let op = onePasswordAgentSocketPath
        if FileManager.default.fileExists(atPath: op) {
            return op
        }
        return nil
    }

    /// Returns true for FIDO2 security-key backed OpenSSH keys (`sk-ssh-ed25519`, `sk-ecdsa`, etc.).
    static func isSecurityKeyFile(path: String) -> Bool {
        let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        if name.contains("_sk") {
            return true
        }
        if let pubPath = publicKeyPath(forPrivateKeyPath: path),
           let pub = try? String(contentsOfFile: pubPath, encoding: .utf8),
           pub.contains("sk-ssh-") || pub.contains("sk-ecdsa-") {
            return true
        }
        if let data = FileManager.default.contents(atPath: path),
           let text = String(data: data.prefix(256), encoding: .utf8),
           text.contains("sk-ssh-") || text.contains("sk-ecdsa-") {
            return true
        }
        return false
    }

    /// Pre-checks whether `hostname:port` already exists in any of the given OpenSSH `known_hosts` files
    /// using `/usr/bin/ssh-keygen -F` so first-time connections go straight to the trust prompt cleanly.
    static func isHostKnown(hostname: String, port: Int, knownHostsFiles: [String]) -> Bool {
        let cleanHost = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return false }
        let lookupTarget = (port == 22) ? cleanHost : "[\(cleanHost)]:\(port)"
        let keygen = "/usr/bin/ssh-keygen"
        guard FileManager.default.isExecutableFile(atPath: keygen) else { return false }

        for path in knownHostsFiles where !path.isEmpty && FileManager.default.fileExists(atPath: path) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: keygen)
            proc.arguments = ["-F", lookupTarget, "-f", path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            if (try? proc.run()) != nil {
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    return true
                }
            }
        }
        return false
    }

    /// Discovers standard and custom private key files inside ~/.ssh.
    static func discoverPrivateKeys() -> [String] {
        let fm = FileManager.default
        let dir = sshDirectory
        guard let contents = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return []
        }

        let preferredOrder = ["id_ed25519", "id_ecdsa", "id_rsa", "id_dsa"]
        var candidates: [String] = []

        for url in contents {
            let name = url.lastPathComponent
            if name.hasSuffix(".pub") || name.hasPrefix("known_hosts") || name == "config" || name == "authorized_keys" {
                continue
            }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                continue
            }
            if let handle = try? FileHandle(forReadingFrom: url) {
                let head = (try? handle.read(upToCount: 64)) ?? Data()
                try? handle.close()
                if let prefix = String(data: head, encoding: .utf8),
                   prefix.contains("PRIVATE KEY") {
                    candidates.append(url.path)
                }
            }
        }

        return candidates.sorted { lhs, rhs in
            let lName = URL(fileURLWithPath: lhs).lastPathComponent
            let rName = URL(fileURLWithPath: rhs).lastPathComponent
            let lIdx = preferredOrder.firstIndex(of: lName) ?? Int.max
            let rIdx = preferredOrder.firstIndex(of: rName) ?? Int.max
            if lIdx != rIdx { return lIdx < rIdx }
            return lName < rName
        }
    }

    static func publicKeyPath(forPrivateKeyPath privatePath: String) -> String? {
        let pub = privatePath + ".pub"
        return FileManager.default.fileExists(atPath: pub) ? pub : nil
    }

    /// Checks whether an OpenSSH or PEM private key file is encrypted with a passphrase.
    static func keyFileRequiresPassphrase(path: String) -> Bool {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            return false
        }
        return keyRequiresPassphrase(contents)
    }

    static func keyRequiresPassphrase(_ key: String) -> Bool {
        if key.contains("Proc-Type: 4,ENCRYPTED") || key.contains("BEGIN ENCRYPTED PRIVATE KEY") {
            return true
        }
        let header = "-----BEGIN OPENSSH PRIVATE KEY-----"
        let footer = "-----END OPENSSH PRIVATE KEY-----"
        guard let start = key.range(of: header), let end = key.range(of: footer), start.upperBound < end.lowerBound else {
            return false
        }
        let b64 = String(key[start.upperBound..<end.lowerBound])
        guard let decoded = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
              decoded.count > 24,
              String(bytes: decoded[0...14], encoding: .utf8) == "openssh-key-v1\u{0}" else {
            return false
        }
        let cipherLen = Int(decoded[15]) << 24 | Int(decoded[16]) << 16 | Int(decoded[17]) << 8 | Int(decoded[18])
        if cipherLen == 4 && decoded.count >= 23,
           String(bytes: decoded[19..<23], encoding: .utf8) == "none" {
            return false
        }
        return true
    }
}
