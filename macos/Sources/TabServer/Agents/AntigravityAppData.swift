import Darwin
import Foundation

/// Where Antigravity CLI keeps its sign-in and conversations, and how Tab removes only what its
/// own background runs left there: `agy acp --help` gives `--gemini-dir .gemini` and
/// `--app-data-dir antigravity-cli`, joined beneath the home folder, as the defaults.
enum AntigravityAppData {
    // MARK: A session's files

    // Where `agy` keeps a session's own files: `<home>/<gemini dir>/<app data dir>`, by default
    // `~/.gemini/antigravity-cli` (`agy help acp`), with `conversations/<session>.db`, its step log,
    // and `brain/<session>/`, its transcript, subagents and inbox. Arguments the provider's
    // settings add, `--gemini-dir` and `--app-data-dir`, move it as they move `agy`'s.

    static let defaultGeminiDirectory = ".gemini"
    static let defaultAppDataDirectory = "antigravity-cli"

    /// The app data root `agy` started with `arguments` and `environment` writes to.
    static func root(arguments: [String], environment: [String: String]) -> URL {
        let appData = value(of: ["--app-data-dir", "--app_data_dir"], in: arguments) ?? defaultAppDataDirectory
        return resolve(appData, against: geminiDirectory(arguments: arguments, environment: environment))
    }

    /// `agy`'s Gemini folder, `~/.gemini` by default, which holds its `config/`.
    static func geminiDirectory(arguments: [String], environment: [String: String]) -> URL {
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        let gemini = value(of: ["--gemini-dir", "--gemini_dir"], in: arguments) ?? defaultGeminiDirectory
        return resolve(gemini, against: URL(fileURLWithPath: home, isDirectory: true))
    }

    /// Whether `arguments` already name the log file `agy acp` writes.
    static func namesLogFile(_ arguments: [String]) -> Bool {
        value(of: ["--log-file", "--cli_log_file"], in: arguments) != nil
    }

    static func conversations(_ root: URL) -> URL { root.appendingPathComponent("conversations", isDirectory: true) }
    static func brain(_ root: URL) -> URL { root.appendingPathComponent("brain", isDirectory: true) }

    /// The last value a flag takes, as `--flag value` or `--flag=value`.
    private static func value(of names: [String], in arguments: [String]) -> String? {
        var found: String?
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            if names.contains(argument), index + 1 < arguments.endIndex {
                found = arguments[index + 1]
                index += 2
                continue
            }
            for name in names where argument.hasPrefix(name + "=") { found = String(argument.dropFirst(name.count + 1)) }
            index += 1
        }
        return found.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func resolve(_ path: String, against base: URL) -> URL {
        let expanded = AgentProviderLaunch.expand(path)
        return expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded, isDirectory: true)
            : base.appendingPathComponent(expanded, isDirectory: true)
    }

    // MARK: Accounts of their own

    /// The app data root of an account's own Gemini folder.
    static func profileRoot(_ profile: URL) -> URL {
        profile.appendingPathComponent(defaultAppDataDirectory, isDirectory: true)
    }

    /// What an account's own folder links from the shared `~/.gemini`: its skill folders,
    /// then its rule and config files.
    static let sharedFolders = ["config/skills", "antigravity-cli/skills"]
    static let sharedFiles = ["AGENTS.md", "GEMINI.md", "config/skills.json", "config/mcp_config.json"]

    /// Links each shared entry of `userGemini` into `profile`. A link that points elsewhere, or
    /// the empty placeholder agy writes when it starts without one, is replaced; a real file
    /// or a folder with something in it is the account's own and stays. A link whose target
    /// is gone is removed. Returns the links made.
    @discardableResult
    static func linkSharedConfig(profile: URL, userGemini: URL) -> [URL] {
        let manager = FileManager.default
        var made: [URL] = []
        for relative in sharedFolders + sharedFiles {
            let link = profile.appendingPathComponent(relative)
            let target = userGemini.appendingPathComponent(relative)
            var info = stat()
            let exists = lstat(link.path, &info) == 0
            let isLink = exists && info.st_mode & S_IFMT == S_IFLNK
            guard manager.fileExists(atPath: target.path) else {
                if isLink { try? manager.removeItem(at: link) }
                continue
            }
            if isLink {
                if (try? manager.destinationOfSymbolicLink(atPath: link.path)) == target.path { continue }
                try? manager.removeItem(at: link)
            } else if exists {
                let kind = info.st_mode & S_IFMT
                if kind == S_IFREG, info.st_size == 0 {
                    try? manager.removeItem(at: link)
                } else if kind == S_IFDIR, (try? manager.contentsOfDirectory(atPath: link.path))?.isEmpty == true {
                    try? manager.removeItem(at: link)
                } else {
                    continue
                }
            }
            do {
                try manager.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
                made.append(link)
            } catch {
                ServerLog.error("Couldn't link Antigravity's shared \(relative) into an account's folder: \(error.localizedDescription)")
            }
        }
        return made
    }

    // MARK: Background runs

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
    static func usageHome(userHome: URL, tokenRoot: URL? = nil, temporary: URL = FileManager.default.temporaryDirectory) -> URL? {
        let manager = FileManager.default
        let token = (tokenRoot ?? root(home: userHome)).appendingPathComponent(tokenName)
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
