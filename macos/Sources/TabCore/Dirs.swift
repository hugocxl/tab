import Foundation

/// Where Tab keeps its files. Everything lives in one profile folder:
/// `~/Library/Application Support/Tab` for release builds, `Tab Dev` for debug
/// builds (`Tab Dev (wt-3513)` for one built from a worktree), or `TAB_DIR`
/// when set.
public struct TabDirs: Sendable, Equatable {
    /// The profile folder.
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// The profile folder for this build and environment, created owner-only
    /// when missing.
    public static func profile(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> TabDirs {
        let root = try resolveRoot(
            override: environment["TAB_DIR"],
            home: environment["HOME"] ?? NSHomeDirectory(),
            name: folderName(debug: Release.isDebugBuild, variant: Release.devVariant)
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return TabDirs(root: root)
    }

    /// Release and debug builds keep their data apart, and so do debug
    /// builds of different worktrees.
    public static func folderName(debug: Bool, variant: String? = nil) -> String {
        guard debug else { return "Tab" }
        return variant.map { "Tab Dev (\($0))" } ?? "Tab Dev"
    }

    static func resolveRoot(override: String?, home: String?, name: String) throws -> URL {
        if let override {
            guard !override.isEmpty else { throw DirsError.emptyOverride }
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        guard let home, !home.isEmpty else { throw DirsError.noHome }
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    /// Server settings: shell, history budget, shell integration.
    public var serverSettings: URL { file("server.json") }
    /// The coding agents the server runs in agent panes.
    public var agentProviders: URL { file("agent-providers.json") }
    /// The user's computers as their app last described them, for agents.
    public var infrastructure: URL { file("infrastructure.json") }
    public var serverLog: URL { file("server.log") }
    public var serverSocket: URL { file("server.sock") }
    /// The server's single-instance lock, holding its pid.
    public var serverPid: URL { file("server.pid") }
    /// Exists while a server runs; one left behind means it didn't stop cleanly.
    public var serverRunning: URL { file("server.running") }
    /// Repositories, sessions, saved screens and history.
    public var sessions: URL { folder("sessions") }
    /// Mobile access settings and paired phones.
    public var remoteAccess: URL { file("remote.json") }
    /// Prompts the server sends to new agents on a schedule.
    public var automations: URL { file("automations.json") }
    /// How the server reaches Apple's push service for paired phones, written by hand.
    public var push: URL { file("push.json") }
    /// App preferences, keymap, commands, remote servers.
    public var settings: URL { file("settings.json") }
    /// Terminal preferences and key bindings.
    public var terminalSettings: URL { file("terminal.json") }
    /// Custom themes in Ghostty's theme format.
    public var themes: URL { folder("themes") }
    /// Repositories, layouts, workspaces and window state.
    public var state: URL { file("state.json") }
    /// What the sidebar last showed: Git facts, repository icons and favicons,
    /// so the next launch draws them before the servers answer.
    public var sidebarCache: URL { file("sidebar-cache.json") }
    /// Proxy settings, excluded from backups.
    public var proxy: URL { file("proxy.json") }
    /// Recovery copies made by restore.
    public var backups: URL { folder("Backups") }
    /// Installed plugin bundles loaded on demand.
    public var plugins: URL { folder("Plugins") }
    /// The `.bundle` directory for an installed plugin; `nil` unless `id` is
    /// a safe identifier of a plugin in `PluginCatalog`, so no identifier
    /// resolves outside `Plugins/`.
    public func pluginBundle(_ id: PluginId) -> URL? {
        guard id.isKnown else { return nil }
        return plugins.appendingPathComponent("\(id.rawValue).bundle", isDirectory: true)
    }
    /// The app's socket for `tab browser` and `tab <folder>`.
    public var appSocket: URL { file("app.sock") }

    private func file(_ name: String) -> URL {
        root.appendingPathComponent(name, isDirectory: false)
    }

    private func folder(_ name: String) -> URL {
        root.appendingPathComponent(name, isDirectory: true)
    }

    /// `$XDG_CONFIG_HOME/tab`, else `~/.config/tab`, which holds the user's
    /// hand-edited `settings.json` (see `TabConfig`).
    public static func configHome(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let xdg = environment["XDG_CONFIG_HOME"], xdg.hasPrefix("/") {
            return URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent("tab", isDirectory: true)
        }
        let home = environment["HOME"] ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".config/tab", isDirectory: true)
    }

    /// `path` written from `~` when it is inside `home`, such as `~/code`;
    /// `nil` outside it, or when the home folder is the root.
    public static func abbreviateHome(_ path: String, home: String) -> String? {
        let home = home.hasSuffix("/") && home.count > 1 ? String(home.dropLast()) : home
        guard home != "/", !home.isEmpty else { return nil }
        if path == home { return "~" }
        guard path.hasPrefix(home + "/") else { return nil }
        return "~" + path.dropFirst(home.count)
    }

    /// `~` and `~/…` expanded against `home`.
    public static func expandHome(_ path: String, home: String = NSHomeDirectory()) -> String {
        if path == "~" { return home }
        guard path.hasPrefix("~/") else { return path }
        return (home as NSString).appendingPathComponent(String(path.dropFirst(2)))
    }
}

public enum DirsError: Error, Equatable, CustomStringConvertible {
    case emptyOverride
    case noHome

    public var description: String {
        switch self {
        case .emptyOverride: return "TAB_DIR must not be empty"
        case .noHome: return "HOME is not set"
        }
    }
}
