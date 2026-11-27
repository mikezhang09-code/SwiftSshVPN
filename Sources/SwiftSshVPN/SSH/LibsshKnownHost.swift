import Foundation
import CSSH

public enum KnownHostStatus {
    case match
    case failure
    case keyMismatch
    case notFound
}

final class LibsshKnownHost {
    var khHandle: OpaquePointer
    weak var sessionActor: SessionActor?

    init(sessionActor: SessionActor, knownHost: OpaquePointer) {
        self.sessionActor = sessionActor
        self.khHandle = knownHost
    }

    deinit {
        libssh2_knownhost_free(khHandle)
    }

    func check(hostName: String, port: Int32, key: [Int8]) -> (status: KnownHostStatus, key: String?) {
        var ptr: UnsafeMutablePointer<libssh2_knownhost>?
        var kcopy = key
        let r = libssh2_knownhost_checkp(
            khHandle,
            hostName,
            port,
            &kcopy,
            key.count,
            LIBSSH2_KNOWNHOST_TYPE_PLAIN | LIBSSH2_KNOWNHOST_KEYENC_RAW,
            &ptr
        )
        switch r {
        case LIBSSH2_KNOWNHOST_CHECK_FAILURE:
            return (.failure, nil)
        case LIBSSH2_KNOWNHOST_CHECK_MATCH:
            let keyStr = ptr.flatMap { $0.pointee.key }.map { String(cString: $0) }
            return (.match, keyStr)
        case LIBSSH2_KNOWNHOST_CHECK_MISMATCH:
            let keyStr = ptr.flatMap { $0.pointee.key }.map { String(cString: $0) }
            return (.keyMismatch, keyStr)
        case LIBSSH2_KNOWNHOST_CHECK_NOTFOUND:
            return (.notFound, nil)
        default:
            return (.failure, nil)
        }
    }

    func readFile(filename: String) async -> String? {
        await sessionActor?.readFile(knownHost: self, filename: filename)
    }

    func writeFile(filename: String) async -> String? {
        await sessionActor?.writeFile(knownHost: self, filename: filename)
    }

    func add(hostname: String, port: Int32? = nil, key: [Int8], keyType: String, comment: String) async -> String? {
        let fullhostname = port.map { "[\(hostname)]:\($0)" } ?? hostname
        let keyTypeCode: Int32
        switch keyType {
        case "ssh-rsa":
            keyTypeCode = LIBSSH2_KNOWNHOST_KEY_SSHRSA
        case "ssh-dss":
            keyTypeCode = LIBSSH2_KNOWNHOST_KEY_SSHDSS
        case "ecdsa-sha2-nistp256":
            keyTypeCode = LIBSSH2_KNOWNHOST_KEY_ECDSA_256
        case "ecdsa-sha2-nistp384":
            keyTypeCode = LIBSSH2_KNOWNHOST_KEY_ECDSA_384
        case "ecdsa-sha2-nistp521":
            keyTypeCode = LIBSSH2_KNOWNHOST_KEY_ECDSA_521
        case "ssh-ed25519", "ed25519":
            keyTypeCode = LIBSSH2_KNOWNHOST_KEY_ED25519
        default:
            return "Unsupported host key type: \(keyType)"
        }
        return await sessionActor?.add(knownHost: self, fullhostname: fullhostname, key: key, keyTypeCode: keyTypeCode, comment: comment)
    }

    static func keyTypeName(_ type: Int32) -> String {
        switch type {
        case LIBSSH2_HOSTKEY_TYPE_RSA: return "ssh-rsa"
        case LIBSSH2_HOSTKEY_TYPE_DSS: return "ssh-dss"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_256: return "ecdsa-sha2-nistp256"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_384: return "ecdsa-sha2-nistp384"
        case LIBSSH2_HOSTKEY_TYPE_ECDSA_521: return "ecdsa-sha2-nistp521"
        case LIBSSH2_HOSTKEY_TYPE_ED25519: return "ssh-ed25519"
        default: return "unknown"
        }
    }
}
