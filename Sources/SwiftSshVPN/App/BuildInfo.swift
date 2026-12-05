import Foundation

/// Which source the running app was built from. `build-app.sh` writes the commit into the
/// app's Info.plist; a build made some other way (`swift run`, tests) reports "unknown".
enum BuildInfo {
    static let commitInfoKey = "SwiftSshVPNGitCommit"

    static func commit(from info: [String: Any]?) -> String {
        guard let value = info?[commitInfoKey] as? String else { return "unknown" }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "unknown" : trimmed
    }

    static let commit = commit(from: Bundle.main.infoDictionary)
}
