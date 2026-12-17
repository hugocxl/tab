import CryptoKit
import Foundation
import TabProtocol

/// Which worktree setup commands the person allowed to run, per Mac and
/// repository. Only a SHA-256 digest of the commands is kept, never the
/// commands themselves, and a Mac's approvals go when it is forgotten.
public struct SetupApprovals {
    private let defaults: UserDefaults
    static let prefix = "newTab.approvedSetup."

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func key(server: ServerId, repository: RepositoryId) -> String {
        "\(prefix)\(server.description).\(repository.description)"
    }

    /// The commands' digest: each one's length then its bytes, so no two lists share one.
    static func digest(_ commands: [String]) -> String {
        var data = Data()
        for command in commands {
            let bytes = Data(command.utf8)
            withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { data.append(contentsOf: $0) }
            data.append(bytes)
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether `commands` are the ones last allowed in `repository` on `server`.
    public func isApproved(_ commands: [String], server: ServerId, repository: RepositoryId) -> Bool {
        // Older versions kept the commands themselves under the repository alone.
        let legacy = "\(Self.prefix)\(repository.description)"
        if let stored = defaults.stringArray(forKey: legacy) {
            defaults.removeObject(forKey: legacy)
            if stored == commands { approve(commands, server: server, repository: repository) }
        }
        return defaults.string(forKey: Self.key(server: server, repository: repository)) == Self.digest(commands)
    }

    public func approve(_ commands: [String], server: ServerId, repository: RepositoryId) {
        defaults.set(Self.digest(commands), forKey: Self.key(server: server, repository: repository))
    }

    /// Forgets every approval for `server`'s repositories.
    public func forget(server: ServerId) {
        let prefix = "\(Self.prefix)\(server.description)."
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }
}
