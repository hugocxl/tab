import AppKit
import TabCore

/// A page of the Settings window, in sidebar order.
public enum SettingsCategory: String, CaseIterable, Sendable {
    case general, interface, appearance, terminal, keyboard, repositories, agents, plugins, notifications, privacy, browser, server, remoteServers, mobile, backup, changelog

    public var title: String {
        switch self {
        case .general: return "General"
        case .interface: return "Interface"
        case .appearance: return "Themes"
        case .terminal: return "Terminal"
        case .keyboard: return "Shortcuts"
        case .repositories: return "Repositories"
        case .agents: return "Agents"
        case .plugins: return "Plugins"
        case .notifications: return "Notifications"
        case .privacy: return "Privacy"
        case .browser: return "Browser"
        case .remoteServers: return "Remote Servers"
        case .server: return "Server"
        case .mobile: return "Mobile"
        case .backup: return "Backup & Restore"
        case .changelog: return "Changelog"
        }
    }

    /// The Tab Icon and colors of the category's icon tile: a gradient from
    /// `top` to `bottom` under a `glyph`-colored icon.
    var icon: (icon: AppIcon, top: UInt32, bottom: UInt32, glyph: UInt32) {
        switch self {
        case .general: return (.settings, 0xA2A2A7, 0x76767B, 0xFFFFFF)
        case .interface: return (.appWindow, 0x5BB2FF, 0x1F6FEB, 0xFFFFFF)
        case .appearance: return (.themes, 0x3FA2FF, 0xC04BF2, 0xFFFFFF)
        case .terminal: return (.bash, 0x3A3A3C, 0x151515, 0x5BE37A)
        case .keyboard: return (.command, 0xF7F7F8, 0xDCDCDF, 0x6E6E73)
        case .repositories: return (.folder, 0x6CB8FF, 0x2F7FE0, 0xFFFFFF)
        case .agents: return (.agents, 0xFFB86B, 0xF2701B, 0xFFFFFF)
        case .plugins: return (.extensions, 0x7C6BFF, 0x4E3CE0, 0xFFFFFF)
        case .notifications: return (.bell, 0xFF8A65, 0xE5484D, 0xFFFFFF)
        case .privacy: return (.hand, 0x5BB2FF, 0x1F6FEB, 0xFFFFFF)
        case .browser: return (.globe, 0x5BB2FF, 0x1F6FEB, 0xFFFFFF)
        case .remoteServers: return (.network, 0x4FD1D5, 0x1E9AA0, 0xFFFFFF)
        case .server: return (.serverRack, 0x4FD1D5, 0x1E9AA0, 0xFFFFFF)
        case .mobile: return (.phone, 0x6BDB7E, 0x2FA84A, 0xFFFFFF)
        case .backup: return (.history, 0x9B9BA0, 0x5F5F64, 0xFFFFFF)
        case .changelog: return (.logs, 0xFFC94A, 0xF29D1B, 0xFFFFFF)
        }
    }

    /// Categories that start a new group in the sidebar, with a gap above.
    var startsGroup: Bool { [.terminal, .agents, .browser, .backup].contains(self) }
}

/// A page opened from a row of a category's page, such as Terminal's
/// Advanced Font Settings.
public enum SettingsSubpage: String, CaseIterable, Sendable {
    case advancedFont
    case working, blocked, error, done
    /// One coding agent's settings; `SettingsModel.provider` says which.
    case agentProvider
    /// One installed plugin's configuration page; `SettingsModel.pluginId` says which.
    case pluginConfig

    public init(_ status: ActivityStatus) {
        switch status {
        case .working: self = .working
        case .blocked: self = .blocked
        case .error: self = .error
        case .done: self = .done
        }
    }

    public var title: String {
        switch self {
        case .advancedFont: return "Advanced Font Settings"
        case .working, .blocked, .error, .done: return status?.title ?? ""
        case .agentProvider: return "Provider"
        case .pluginConfig: return "Plugin"
        }
    }

    public var category: SettingsCategory {
        switch self {
        case .advancedFont: return .terminal
        case .working, .blocked, .error, .done: return .notifications
        case .agentProvider: return .agents
        case .pluginConfig: return .plugins
        }
    }

    /// The status a Notifications subpage is about.
    public var status: ActivityStatus? {
        switch self {
        case .advancedFont, .agentProvider, .pluginConfig: return nil
        case .working: return .working
        case .blocked: return .blocked
        case .error: return .error
        case .done: return .done
        }
    }
}

/// One setting as Settings lists and searches it.
public struct SettingItem: Equatable, Sendable {
    public let id: String
    public let label: String
    public let description: String
    public let category: SettingsCategory
    public let section: String
    /// The subpage the row is on, `nil` for the category's own page.
    public let subpage: SettingsSubpage?

    public init(_ id: String, _ label: String, _ description: String, _ category: SettingsCategory, _ section: String,
                subpage: SettingsSubpage? = nil) {
        self.id = id
        self.label = label
        self.description = description
        self.category = category
        self.section = section
        self.subpage = subpage
    }

    /// Whether every word of `query` (lowercased) appears in the item's
    /// category, section, id, label or description.
    public func matches(_ query: String) -> Bool {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let text = [category.title, section, id, label, description].joined(separator: " ").lowercased()
        return words.allSatisfy { text.contains($0) }
    }
}

/// Every setting the Settings window shows, in page order. Keyboard
/// shortcuts and custom commands are added from the shortcut catalog and
/// the user's commands.
public enum SettingsCatalog {
    public static let items: [SettingItem] = [
        SettingItem("remote-servers", "Remote Servers", "Manage SSH connections, passwords and server groups.", .remoteServers, "Remote Servers"),
        // General
        SettingItem("close-behavior", "When closing tabs or panes", "Close sessions unused by other panes, or detach to keep them running and reopen them from Detached Terminals.", .general, "Closing terminals"),
        SettingItem("confirm-process", "Confirm before closing a running process", "Ask before ending a running command. Detaching never requires confirmation.", .general, "Closing terminals"),
        SettingItem("file-opener", "Open files with", "Opens files you click in a terminal. Files open in the Tab editor or another application.", .general, "Files"),
        SettingItem("worktree-location", "Worktree location", "Where new worktrees go, such as ../{base-dir}.{branch}. Must include {branch}; also supports {repository-name} and {base-dir}. Relative paths start in the repository folder. Saved as worktrees.location in ~/.config/tab/settings.json; a repository's .config/tab/settings.json overrides it.", .general, "Worktrees"),
        SettingItem("repository-commands", "Run each repository's commands",
                    "A repository's .config/tab/settings.json can list open and close commands, which run when you add or remove it and when you create or remove its worktrees. They are the repository's code, so they run only for the repositories turned on here. Your own commands in ~/.config/tab/settings.json always run.",
                    .repositories, "Repository commands"),
        SettingItem("update-status", "Software updates", "Check for new versions of Tab.", .general, "Updates"),
        SettingItem("update-auto-download", "Download new updates when available", "Download updates in the background, except on a Low Data Mode or hotspot network.", .general, "Updates"),
        SettingItem("update-auto-install", "Install updates automatically", "Install when Tab quits, and relaunch into the new version while you’re away or Tab is hidden, just as it was. Your terminals and agents keep running.", .general, "Updates"),
        SettingItem("update-auto-server-restart", "Restart the server automatically", "Move the server to the new version while you’re away and no program or agent is working. Terminals reopen where they were, with their output.", .general, "Updates"),
        // Appearance
        SettingItem("light-theme", "Light theme", "Colors for the interface and terminals when macOS uses light appearance.", .appearance, "Themes"),
        SettingItem("dark-theme", "Dark theme", "Colors for the interface and terminals when macOS uses dark appearance.", .appearance, "Themes"),
        SettingItem("sidebar", "Expand sidebar", "Show repository names alongside their icons in the workspace sidebar.", .interface, "Window"),
        SettingItem("sidebar-layout", "Sidebar layout", "Group tabs under their repositories, or list only the open tabs, each showing its repository.", .interface, "Window"),
        SettingItem("color-scheme", "Color scheme", "Choose an appearance or follow macOS.", .interface, "Appearance"),
        SettingItem("interface-style", "Interface style", "Native macOS glass, always tinted with your theme.", .interface, "Appearance"),
        SettingItem("glass-panes", "Use glass for panes", "Web pages and simulator screens keep their own backgrounds.", .interface, "Appearance"),
        SettingItem("pane-style", "Pane style", "Floating cards with room around them, or panes joined edge to edge.", .interface, "Appearance"),
        SettingItem("preserve-pane-width", "Preserve pane width when resizing sidebar", "", .interface, "Window"),
        SettingItem("sidebar-gesture", "Use a gesture to toggle the sidebar", "Option-scroll always scrolls content sideways.", .interface, "Window"),
        SettingItem("animation-style", "Animation style", "Pane transitions and sidebars follow this style. Reduce Motion turns animations off.", .interface, "Animation"),
        // Terminal
        SettingItem("typography-preview", "", "", .terminal, "Typography"),
        SettingItem("font-family", "Terminal font", "", .terminal, "Typography"),
        SettingItem("font-size", "Font size", "", .terminal, "Typography"),
        SettingItem("font-style", "Style", "", .terminal, "Typography"),
        SettingItem("font-advanced", "Advanced", "", .terminal, "Typography"),
        SettingItem("advanced-preview", "", "", .terminal, "Advanced Font Settings", subpage: .advancedFont),
        SettingItem("character-spacing", "Character spacing", "", .terminal, "Advanced Font Settings", subpage: .advancedFont),
        SettingItem("line-height", "Line height", "", .terminal, "Advanced Font Settings", subpage: .advancedFont),
        SettingItem("ligatures", "Ligatures", "", .terminal, "Advanced Font Settings", subpage: .advancedFont),
        SettingItem("font-smoothing", "Font smoothing", "", .terminal, "Advanced Font Settings", subpage: .advancedFont),
        SettingItem("fallback-fonts", "Fallback fonts", "Used in order for characters the terminal font doesn't have.", .terminal, "Advanced Font Settings", subpage: .advancedFont),
        SettingItem("improve-contrast", "Improve text contrast", "Adjust unreadable text against its background.", .terminal, "Colors"),
        SettingItem("force-theme-palette", "Force theme palette for text", "Map text colors to the nearest theme color.", .terminal, "Colors"),
        SettingItem("display-p3", "Use Display P3 color space", "Read theme and program colors as wide-gamut Display P3.", .terminal, "Colors"),
        SettingItem("cursor-preview", "", "", .terminal, "Cursor"),
        SettingItem("cursor-style", "Cursor style", "", .terminal, "Cursor"),
        SettingItem("cursor-blink", "Blink speed", "", .terminal, "Cursor"),
        SettingItem("force-cursor-style", "Force style", "Ignore application requests to change cursor shape.", .terminal, "Cursor"),
        SettingItem("option-key", "Option key", "", .terminal, "Keyboard"),
        SettingItem("smooth-scrolling", "Smooth scrolling", "", .terminal, "Scrolling"),
        SettingItem("selection-preview", "", "", .terminal, "Selection"),
        SettingItem("copy-on-select", "Copy on selection", "", .terminal, "Selection"),
        SettingItem("copy-animation", "Play animation on copy", "", .terminal, "Selection"),
        SettingItem("selection-foreground", "Foreground", "", .terminal, "Selection"),
        SettingItem("selection-background", "Background", "", .terminal, "Selection"),
        SettingItem("rounded-selection", "Rounded corners", "", .terminal, "Selection"),
        SettingItem("app-links", "Links that open apps", "", .terminal, "Links"),
        SettingItem("generated-titles", "Prefer generated titles", "", .terminal, "Titles"),
        SettingItem("startup-command", "Startup command", "", .terminal, "Shell"),
        // Agents
        SettingItem("agent-computer", "Computer", "Whose coding agents to manage: this Mac's, or a remote server's. Each computer runs its own.", .agents, "Providers"),
        SettingItem("agent-providers", "Providers", "The coding agents and accounts you added. Agent panes, the model menu and AI usage offer only these.", .agents, "Providers"),
        SettingItem("agent-check-providers", "Check providers", "Looks for each provider's CLI and sign-in again. A sign-in or install that finishes is noticed by itself.", .agents, "Providers"),
        SettingItem("agent-add-provider", "Add provider", "Claude Code, Codex, Antigravity CLI, Gemini CLI, OpenCode, Grok, Kiro or any agent that speaks the Agent Client Protocol. Add one again for another account, such as work and personal.", .agents, "Providers"),
        SettingItem("agent-copy-providers", "Copy providers", "Adds this Mac's providers to the remote server shown, so they aren't set up again by hand.", .agents, "Providers"),
        SettingItem("agent-provider-enabled", "Provider", "", .agents, "Provider", subpage: .agentProvider),
        SettingItem("agent-provider-status", "Status", "Whether this provider can run conversations, and the step that fixes it when it can't.", .agents, "Provider", subpage: .agentProvider),
        SettingItem("agent-provider-version", "Version", "The installed version, the latest release and the oldest one Tab works with.", .agents, "Provider", subpage: .agentProvider),
        SettingItem("agent-provider-sign-in", "Sign-in", "", .agents, "Provider", subpage: .agentProvider),
        SettingItem("agent-provider-sign-in-method", "Sign-in method", "Your Google account uses its Antigravity plan; an API key bills usage to the key.", .agents, "Sign-in", subpage: .agentProvider),
        SettingItem("agent-provider-sign-in-key", "API key", "Saved under the provider's variables, in plain text on this Mac.", .agents, "Sign-in", subpage: .agentProvider),
        SettingItem("agent-provider-name", "Name", "Shown in the model menu, AI usage and on agent panes.", .agents, "General", subpage: .agentProvider),
        SettingItem("agent-provider-id", "ID", "Conversations name their provider by it.", .agents, "General", subpage: .agentProvider),
        SettingItem("agent-provider-accent", "Accent color", "A dot beside the provider's logo in the model menu and AI usage, to tell accounts apart.", .agents, "General", subpage: .agentProvider),
        SettingItem("agent-provider-executable", "Executable", "The CLI to run: a command on PATH, or a full path.", .agents, "Runtime", subpage: .agentProvider),
        SettingItem("agent-provider-home", "Config folder", "Where the CLI keeps its sign-in, settings and conversations. Another folder can sign in to another account.", .agents, "Runtime", subpage: .agentProvider),
        SettingItem("agent-provider-shadow-home", "Account folder", "Keeps this account's sign-in apart while sharing conversations, skills and settings with the Codex folder. Empty signs in to the Codex folder itself.", .agents, "Runtime", subpage: .agentProvider),
        SettingItem("agent-provider-arguments", "Launch arguments", "Added to the command line when a conversation starts.", .agents, "Runtime", subpage: .agentProvider),
        SettingItem("agent-provider-auto-compact", "Auto-compact after", "Compact the conversation at this many tokens, from 100,000 to 1,000,000. Leave it empty for Claude's default.", .agents, "Runtime", subpage: .agentProvider),
        SettingItem("agent-provider-variables", "Variables", "API keys, base URLs and other settings for the CLI, saved in plain text on this Mac.", .agents, "Environment", subpage: .agentProvider),
        SettingItem("agent-provider-models", "Models", "Favorites come first in the model menu, and hidden models stay out of it.", .agents, "Models", subpage: .agentProvider),
        SettingItem("agent-provider-custom-model", "Add model", "A model the CLI accepts but doesn't list, by its ID.", .agents, "Models", subpage: .agentProvider),
        SettingItem("agent-provider-integration", "Tab integration", "Installs Tab's skill and session hooks into this provider's config folder so it works smoothly in Tab.", .agents, "Integration", subpage: .agentProvider),
        SettingItem("agent-provider-remove", "Remove provider", "Its conversations stay in their panes but can't continue.", .agents, "Removal", subpage: .agentProvider),
        // Plugins
        SettingItem("plugins", "Plugins", "Install, uninstall and configure optional plugins such as Explorer, Diff View and Snapshot.", .plugins, "Plugins"),
        // Notifications
        SettingItem("notification-position", "Notification position", "Where the window shows updates, connection problems and confirmations.", .notifications, "In-App Notifications"),
        SettingItem("activity-tabs", "Show activity in tabs", "Sidebar cards and pane headers show what programs and agents are doing.", .notifications, "Program Activity"),
        SettingItem("activity-system", "Show system notifications", "Post a macOS notification when a pane you aren't looking at changes status.", .notifications, "Program Activity"),
        SettingItem("activity-badge", "Badge Dock icon", "Count the panes that need you on Tab's Dock icon.", .notifications, "Program Activity"),
        SettingItem("activity-sounds", "Play sounds", "Play a short sound when a pane changes status.", .notifications, "Program Activity"),
    ] + ActivityStatus.allCases.map { status in
        SettingItem("status-\(status.rawValue)", status.title, status.summary, .notifications, activityStatuses)
    } + [
        SettingItem("terminal-notifications", "Terminal notifications", "Programs can send notifications with OSC 9 or OSC 777", .notifications, "System Notifications"),
    ] + ActivityStatus.allCases.flatMap { status in
        statusItems(status)
    } + [
        // Privacy
        SettingItem("privacy-camera", "Camera", "Lets programs take photos and record video.", .privacy, "Permissions"),
        SettingItem("privacy-microphone", "Microphone", "Lets programs record audio. Tab also uses it for dictation.", .privacy, "Permissions"),
        SettingItem("privacy-contacts", "Contacts", "Lets programs read and change your contacts.", .privacy, "Permissions"),
        SettingItem("privacy-calendars", "Calendars", "Lets programs read and add calendar events.", .privacy, "Permissions"),
        SettingItem("privacy-reminders", "Reminders", "Lets programs read and add reminders.", .privacy, "Permissions"),
        SettingItem("privacy-photos", "Photos", "Lets programs read and add to your photo library.", .privacy, "Permissions"),
        SettingItem("privacy-location", "Location Services", "Lets programs find this Mac's location.", .privacy, "Permissions"),
        SettingItem("privacy-bluetooth", "Bluetooth", "Lets programs find and connect to Bluetooth devices.", .privacy, "Permissions"),
        SettingItem("privacy-automation", "Automation", "Lets programs control other apps, such as with osascript. macOS asks once for each app; review the answers in System Settings.", .privacy, "Terminal Programs"),
        SettingItem("privacy-files", "Full Disk Access", "Lets programs read protected folders, such as Mail and Safari data.", .privacy, "Terminal Programs"),
        SettingItem("agent-remote-images", "Load remote images", "Images an agent's answer names by a web address. Click to load shows the site first; Never shows only the link and loads no link icons. Repository files always load.", .privacy, "Agent Conversations"),
        // Browser
        SettingItem("browser-enabled", "Enable built-in browser", "Open web pages in browser tabs and let tab browser commands drive them.", .browser, "General"),
        SettingItem("browser-terminal-links", "Open terminal links in the browser", "Command-click a web link in a terminal to open it in a browser tab instead of your system browser.", .browser, "General"),
        SettingItem("browser-search-engine", "Search engine", "Searches typed in the address bar use this engine.", .browser, "Browsing"),
        SettingItem("browser-home-page", "Home page", "The page new browser tabs open to. Leave it empty for the start page.", .browser, "Browsing"),
        SettingItem("browser-memory-saver", "Memory Saver", "Unload pages that have been out of view this long. They load again when you return, except pages playing media, downloading, in use by an agent, or holding something you typed.", .browser, "Browsing"),
        SettingItem("browser-profiles", "Profiles", "Profiles keep cookies and logins apart. New browser panes use the default profile.", .browser, "Profiles"),
        SettingItem("browser-import", "Import from another browser", "Bring history, bookmarks, or sign-ins from Safari, Chrome or Firefox on this Mac.", .browser, "Profiles"),
        // Server
        SettingItem("server", "Local server", "View the version and connection status of the local server that keeps your terminal sessions running.", .server, "Connection"),
        SettingItem("stop-server", "Stop Server", "End all sessions on this device and stop the server. A confirmation is required.", .server, "Server control"),
        SettingItem("restart-server", "Restart Server", "Start the server again. Terminals reopen where they were, with their output.", .server, "Server control"),
        // Mobile
        SettingItem("mobile-access", "Allow mobile devices", "Let paired phones reach this device's server over the local network or a VPN. A paired phone gets full terminal access.", .mobile, "Access"),
        SettingItem("mobile-port", "Port", "Network port phones connect to, from 1024 to 65535.", .mobile, "Access"),
        SettingItem("mobile-keep-awake", "Keep this Mac awake", "While a phone is paired, the Mac doesn't sleep when idle, so the phone can always reach it. The display still sleeps, and closing a laptop's lid still sleeps the Mac.", .mobile, "Access"),
        SettingItem("mobile-status", "Status", "Whether phones can reach this device right now.", .mobile, "Access"),
        SettingItem("mobile-pair", "Pair a phone", "Show a one-time code to scan with the Tab app.", .mobile, "Pairing"),
        SettingItem("mobile-devices", "Paired devices", "Phones that can connect. Revoking one disconnects it immediately.", .mobile, "Devices"),
        // Backup
        SettingItem("backup-export", "Export backup", "Save settings, themes, repositories, workspaces, and terminal layouts to a .tab file.", .backup, "Backup & Restore"),
        SettingItem("backup-restore", "Restore backup", "Choose a .tab backup. It is restored the next time Tab opens, with a recovery copy in the Backups folder.", .backup, "Backup & Restore"),
        SettingItem("backup-folder", "Backups folder", "Recovery copies made before a backup is restored.", .backup, "Configuration"),
    ]

    /// The section of the status rows, shown without a title.
    static let activityStatuses = "Activity Statuses"

    /// A status page's rows: whether it shows, where, and its sound.
    private static func statusItems(_ status: ActivityStatus) -> [SettingItem] {
        let id = status.rawValue
        let page = SettingsSubpage(status)
        let title = status.title
        return [
            SettingItem("\(id)-enabled", "Enable status", status.summary, .notifications, title, subpage: page),
            SettingItem("\(id)-tabs", "Show activity in tabs", "", .notifications, "\(title) Alerts", subpage: page),
            SettingItem("\(id)-system", "Show system notifications", "", .notifications, "\(title) Alerts", subpage: page),
            SettingItem("\(id)-badge", "Badge Dock icon", "", .notifications, "\(title) Alerts", subpage: page),
            SettingItem("\(id)-play", "Play sound", "", .notifications, "\(title) Sound", subpage: page),
            SettingItem("\(id)-sound", "Sound", "", .notifications, "\(title) Sound", subpage: page),
        ]
    }

    /// Sections that group rows into their own card without a title.
    static let untitledSections: Set<String> = Set([activityStatuses, "Removal"] + ActivityStatus.allCases.flatMap {
        ["\($0.title) Alerts", "\($0.title) Sound"]
    })

    /// A line under a section's title.
    static let sectionSubtitles = ["Program Activity": "How status from processes and agents is handled",
                                   "Providers": "Only providers configured here appear in agent panes and AI usage"]

    private static let byId: [String: SettingItem] = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })

    public static func item(_ id: String) -> SettingItem? { byId[id] }

    /// Every shortcut, ordered and grouped by its catalog category.
    public static func shortcutItems() -> [SettingItem] {
        ShortcutGroup.allCases.flatMap { group in
            ShortcutCatalog.all.filter { $0.group == group }.map { shortcut in
                SettingItem("shortcut.\(shortcut.name)", shortcut.label, "", .keyboard, group.title)
            }
        }
    }

    /// Every row the window can show.
    public static func searchIndex() -> [SettingItem] {
        items + shortcutItems()
    }

    /// The rows matching `query`, in page order.
    public static func search(_ query: String) -> [SettingItem] {
        searchIndex().filter { $0.matches(query) }
    }
}
