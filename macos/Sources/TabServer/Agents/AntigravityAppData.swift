import Foundation

/// Where Antigravity CLI keeps its sign-in and conversations, and how Tab removes only what its
/// own background runs left there: `agy acp --help` gives `--gemini-dir .gemini` and
/// `--app-data-dir antigravity-cli`, joined beneath the home folder, as the defaults.
enum AntigravityAppData {
    /// The file a Google sign-in is kept in when `agy` stores it in a file rather than the keychain.
    static let tokenName = "antigravity-oauth-token"

    /// `~/.gemini/antigravity-cli` beneath `home`.
    static func root(home: URL) -> URL {
        home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
    }

    /// A throwaway home folder for `agy usage`, holding only a copy of the file sign-in in
    /// `userHome`, so the conversation the command records lands there and goes with it. Nil
    /// when the sign-in isn't a file, such as one kept in the keychain. `agy usage` reads its
    /// sign-in beneath `$HOME`, so the home folder itself is what changes.
    static func usageHome(userHome: URL, temporary: URL = FileManager.default.temporaryDirectory) -> URL? {
        let manager = FileManager.default
        let token = root(home: userHome).appendingPathComponent(tokenName)
        guard (try? manager.attributesOfItem(atPath: token.path))?[.type] as? FileAttributeType == .typeRegular else { return nil }
        let home = temporary.appendingPathComponent(AgentProviderLaunch.scratchPrefix + "usage-" + UUID().uuidString.prefix(8).lowercased(),
                                                    isDirectory: true)
        let folder = root(home: home)
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
            try manager.createDirectory(at: home.appendingPathComponent("tmp", isDirectory: true), withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(tokenName)
            try manager.copyItem(at: token, to: copy)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
        } catch {
            try? manager.removeItem(at: home)
            return nil
        }
        return home
    }

    /// `base` for a run in `usageHome`: its home and temporary folder, and the file sign-in it holds.
    static func usageEnvironment(_ base: [String: String], home: URL) -> [String: String] {
        var environment = base
        environment["HOME"] = home.path
        environment["TMPDIR"] = home.appendingPathComponent("tmp", isDirectory: true).path
        // The 1.5 CLI keeps a Google sign-in in the keychain unless it believes it runs over SSH;
        // this keeps it on the copied file.
        if environment["SSH_CONNECTION"]?.isEmpty != false { environment["SSH_CONNECTION"] = "127.0.0.1 0 127.0.0.1 0" }
        environment["AGY_ACP_FORCE_FILE_STORAGE"] = "1"
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        return environment
    }

    /// Whether launch arguments move the app data elsewhere, so `root(home:)` isn't where a run writes.
    static func movesAppData(_ arguments: [String]) -> Bool {
        arguments.contains { argument in
            ["--gemini-dir", "--gemini_dir", "--app-data-dir", "--app_data_dir"].contains {
                argument == $0 || argument.hasPrefix($0 + "=")
            }
        }
    }

    /// Whether `id` has the shape of a conversation ID, a lowercase UUID, so it can name nothing else.
    static func isConversationID(_ id: String) -> Bool {
        id.count == 36 && UUID(uuidString: id) != nil && id == id.lowercased()
    }

    /// Removes the conversation `id` from `root`: `conversations/<id>.db`, `brain/<id>/` and
    /// `annotations/<id>.pbtxt`, only when its database was made at or after `createdAfter`, so
    /// a conversation that existed before the run that got this ID back is never touched.
    /// Returns what it removed.
    @discardableResult
    static func removeConversation(_ id: String, root: URL, createdAfter: Date) -> [URL] {
        guard isConversationID(id) else { return [] }
        let manager = FileManager.default
        let database = root.appendingPathComponent("conversations/\(id).db")
        guard let attributes = try? manager.attributesOfItem(atPath: database.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let created = attributes[.creationDate] as? Date,
              created.timeIntervalSince(createdAfter) >= -1 else { return [] }
        var removed: [URL] = []
        for url in [database, root.appendingPathComponent("conversations/\(id).db-wal"),
                    root.appendingPathComponent("conversations/\(id).db-shm"),
                    root.appendingPathComponent("brain/\(id)", isDirectory: true),
                    root.appendingPathComponent("annotations/\(id).pbtxt")] {
            // A link would lead outside the folder; leave it.
            guard let type = (try? manager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType,
                  type != .typeSymbolicLink else { continue }
            if (try? manager.removeItem(at: url)) != nil { removed.append(url) }
        }
        return removed
    }
}
