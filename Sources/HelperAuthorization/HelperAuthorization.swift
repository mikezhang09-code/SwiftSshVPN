import Foundation
import Security

/// Root-owned record written at helper install time describing which local client may
/// control the privileged helper. Shared by the app (writer) and the daemon (reader).
public struct AuthorizedClientRecord: Codable, Equatable, Sendable {
    /// UID of the user who installed the helper.
    public var uid: UInt32
    /// Lowercase hex code-directory hash of the installing app's running code.
    /// Empty when the app could not determine its own signature (UID-only authorization).
    public var cdhash: String

    public init(uid: UInt32, cdhash: String) {
        self.uid = uid
        self.cdhash = cdhash.lowercased()
    }
}

public enum ClientAuthorizationDecision: Equatable, Sendable {
    case authorized
    case denied(String)

    public var isAuthorized: Bool { self == .authorized }
}

public enum HelperAuthorization {
    public static let recordFileName = "authorized-client.json"

    public static func decide(
        peerUid: UInt32,
        peerCdhash: String?,
        record: AuthorizedClientRecord?
    ) -> ClientAuthorizationDecision {
        guard let record else {
            return .denied("helper has no authorized client record; reinstall the helper from the app")
        }
        guard peerUid == record.uid else {
            return .denied("peer uid \(peerUid) is not the authorized user")
        }
        if !record.cdhash.isEmpty {
            guard let peerCdhash, peerCdhash.lowercased() == record.cdhash else {
                return .denied("peer code identity does not match the authorized app")
            }
        }
        return .authorized
    }

    public static func encode(_ record: AuthorizedClientRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(record)
    }

    public static func decode(_ data: Data) -> AuthorizedClientRecord? {
        guard let record = try? JSONDecoder().decode(AuthorizedClientRecord.self, from: data) else { return nil }
        return AuthorizedClientRecord(uid: record.uid, cdhash: record.cdhash)
    }

    /// cdhash of the calling process' own running code.
    public static func selfCdhash() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        return cdhash(of: code)
    }

    /// cdhash of the process identified by `auditToken` (raw `audit_token_t` bytes), after
    /// confirming its running code is still valid against its signature.
    public static func cdhash(forAuditToken auditToken: Data) -> String? {
        let attrs = [kSecGuestAttributeAudit: auditToken] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code else { return nil }
        guard SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return nil }
        return cdhash(of: code)
    }

    private static func cdhash(of code: SecCode) -> String? {
        // SecCodeRef is a SecStaticCodeRef subtype; signing info is read from the running guest.
        let staticView = unsafeBitCast(code, to: SecStaticCode.self)
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticView, [], &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let unique = dict[kSecCodeInfoUnique as String] as? Data,
              !unique.isEmpty else {
            return nil
        }
        return unique.map { String(format: "%02x", $0) }.joined()
    }
}
