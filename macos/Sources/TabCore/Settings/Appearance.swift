import Foundation

/// Which computers' repositories the sidebar shows.
public enum SidebarHost: Hashable, Codable, Sendable {
    case all
    case local
    case server(ServerId)

    public func matches(_ server: ServerId) -> Bool {
        switch self {
        case .all: return true
        case .local: return server.isLocal
        case .server(let id): return id == server
        }
    }

    /// `all`, `local`, or the server's id.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        switch text {
        case "all": self = .all
        case "local": self = .local
        default:
            guard let server = ServerId(text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "expected all, local or a server id")
            }
            self = .server(server)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .all: try container.encode("all")
        case .local: try container.encode("local")
        case .server(let id): try container.encode(id.description)
        }
    }
}

public enum RepositoryOrder: String, Codable, Sendable, CaseIterable {
    case manual, name, nameDescending, recentlyActive, dateAdded
}

/// The plugin panel pinned on the right of the workspace, or `.none`.
public enum SidePanel: Hashable, Codable, Sendable {
    case none
    case panel(String)

    public static let files = SidePanel.panel("files")
    public static let sourceControl = SidePanel.panel("sourceControl")

    public var panelId: String? {
        switch self {
        case .none: return nil
        case .panel(let id): return id
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if raw.isEmpty || raw == "none" {
            self = .none
        } else {
            self = .panel(raw)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .none: try container.encode("none")
        case .panel(let id): try container.encode(id)
        }
    }
}

/// The appearance used to select the light or dark theme.
public enum InterfaceColorScheme: String, Codable, Sendable, CaseIterable {
    case auto, light, dark
}

/// The material used throughout the native interface.
public enum InterfaceStyle: String, Codable, Sendable, CaseIterable {
    case classic, glass
}

/// How panes sit in the window: floating cards with gaps around them, or joined edge to
/// edge with a hairline between them.
public enum PaneStyle: String, Codable, Sendable, CaseIterable {
    case comfortable, compact
}

/// The timing of pane and sidebar transitions.
public enum InterfaceAnimation: String, Codable, Sendable, CaseIterable {
    case snappy, natural, off
}

/// How the sidebar lists tabs: under their repositories, or as one flat list of
/// the open ones, each card naming its repository.
public enum SidebarLayout: String, Codable, Sendable, CaseIterable {
    case repositories
    case tabs
}

/// An optional trackpad gesture for opening and closing the sidebar.
public enum SidebarGesture: String, Codable, Sendable, CaseIterable {
    case off, swipe
}

/// How the app looks and what the sidebar and panels remember.
public struct Appearance: Codable, Equatable, Sendable {
    /// The system appearance, or an explicit light or dark appearance.
    public var colorScheme: InterfaceColorScheme
    /// Classic opaque surfaces or theme-tinted macOS glass.
    public var interfaceStyle: InterfaceStyle
    /// Extends Glass to pane backgrounds; content colors remain intact.
    public var glassPanes: Bool
    /// Floating pane cards, or panes joined edge to edge.
    public var paneStyle: PaneStyle
    /// Pane and sidebar transitions, subject to Reduce Motion.
    public var animationStyle: InterfaceAnimation
    /// Resizes the window with the sidebar to preserve the content width.
    public var preservePaneWidth: Bool
    /// The trackpad gesture used to toggle the sidebar.
    public var sidebarGesture: SidebarGesture
    public var darkTheme: String
    public var lightTheme: String
    public var sidebarExpanded: Bool
    public var sidebarLayout: SidebarLayout
    public var sidebarHost: SidebarHost
    /// The expanded sidebar's width, as last dragged.
    public var sidebarExpandedWidth: Double?
    public var worktreeRecent: [RepositoryId]
    public var repositoryRecent: [RepositoryId]
    /// Recently run palette commands, most recent first.
    public var paletteRecent: [String]
    /// The sidebar has the keyboard rather than the workspace.
    public var sidebarFocus: Bool
    public var sidebarRepositoryOrder: RepositoryOrder
    public var sidePanel: SidePanel
    /// The tab the right sidebar opens on when it is shown again.
    public var lastSidePanel: SidePanel
    public var sidePanelWidth: Double?
    /// A project's right sidebar width, as last dragged.
    public var projectPanelWidth: Double?
    /// Shows changed files as a folder tree in Source Control.
    public var sourceControlTree: Bool
    /// The left sidebar's footer card left open, such as AI usage. It stays
    /// open until closed with its button, across collapses and relaunches.
    public var sidebarCard: String?

    enum CodingKeys: String, CodingKey {
        case colorScheme
        case interfaceStyle
        case glassPanes
        case paneStyle
        case animationStyle
        case preservePaneWidth
        case sidebarGesture
        case darkTheme, lightTheme, sidebarExpanded, sidebarLayout, sidebarHost, sidebarExpandedWidth
        case worktreeRecent, paletteRecent, repositoryRecent
        case sidebarFocus, sidePanel, lastSidePanel, sidePanelWidth, sourceControlTree, sidebarRepositoryOrder
        case sidebarCard, projectPanelWidth
    }

    public init() {
        colorScheme = .auto
        interfaceStyle = .classic
        glassPanes = true
        paneStyle = .comfortable
        animationStyle = .natural
        preservePaneWidth = false
        sidebarGesture = .off
        darkTheme = ThemeCatalog.defaultDark
        lightTheme = ThemeCatalog.defaultLight
        sidebarExpanded = true
        sidebarLayout = .repositories
        sidebarHost = .all
        sidebarExpandedWidth = nil
        worktreeRecent = []
        repositoryRecent = []
        paletteRecent = []
        sidebarFocus = false
        sidebarRepositoryOrder = .manual
        sidePanel = .none
        lastSidePanel = .files
        sidePanelWidth = nil
        projectPanelWidth = nil
        sourceControlTree = false
        sidebarCard = nil
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let d = Appearance()
        colorScheme = try container.value(.colorScheme, d.colorScheme)
        interfaceStyle = try container.value(.interfaceStyle, d.interfaceStyle)
        glassPanes = try container.value(.glassPanes, d.glassPanes)
        paneStyle = try container.value(.paneStyle, d.paneStyle)
        animationStyle = try container.value(.animationStyle, d.animationStyle)
        preservePaneWidth = try container.value(.preservePaneWidth, d.preservePaneWidth)
        sidebarGesture = try container.value(.sidebarGesture, d.sidebarGesture)
        darkTheme = try container.value(.darkTheme, d.darkTheme)
        lightTheme = try container.value(.lightTheme, d.lightTheme)
        sidebarExpanded = try container.value(.sidebarExpanded, d.sidebarExpanded)
        sidebarLayout = try container.value(.sidebarLayout, d.sidebarLayout)
        sidebarHost = try container.value(.sidebarHost, d.sidebarHost)
        sidebarExpandedWidth = try container.decodeIfPresent(Double.self, forKey: .sidebarExpandedWidth)
        worktreeRecent = try container.value(.worktreeRecent, d.worktreeRecent)
        repositoryRecent = try container.value(.repositoryRecent, d.repositoryRecent)
        paletteRecent = try container.value(.paletteRecent, d.paletteRecent)
        sidebarFocus = try container.value(.sidebarFocus, d.sidebarFocus)
        sidebarRepositoryOrder = try container.value(.sidebarRepositoryOrder, d.sidebarRepositoryOrder)
        sidePanel = try container.value(.sidePanel, d.sidePanel)
        lastSidePanel = try container.value(.lastSidePanel, d.lastSidePanel)
        sourceControlTree = try container.value(.sourceControlTree, d.sourceControlTree)
        sidePanelWidth = try container.decodeIfPresent(Double.self, forKey: .sidePanelWidth)
        projectPanelWidth = try container.decodeIfPresent(Double.self, forKey: .projectPanelWidth)
        sidebarCard = try container.decodeIfPresent(String.self, forKey: .sidebarCard)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(colorScheme, forKey: .colorScheme)
        try container.encode(interfaceStyle, forKey: .interfaceStyle)
        try container.encode(glassPanes, forKey: .glassPanes)
        try container.encode(paneStyle, forKey: .paneStyle)
        try container.encode(animationStyle, forKey: .animationStyle)
        try container.encode(preservePaneWidth, forKey: .preservePaneWidth)
        try container.encode(sidebarGesture, forKey: .sidebarGesture)
        try container.encode(darkTheme, forKey: .darkTheme)
        try container.encode(lightTheme, forKey: .lightTheme)
        try container.encode(sidebarExpanded, forKey: .sidebarExpanded)
        try container.encode(sidebarLayout, forKey: .sidebarLayout)
        try container.encode(sidebarHost, forKey: .sidebarHost)
        try container.encodeIfPresent(sidebarExpandedWidth, forKey: .sidebarExpandedWidth)
        try container.encode(worktreeRecent, forKey: .worktreeRecent)
        try container.encode(repositoryRecent, forKey: .repositoryRecent)
        try container.encode(paletteRecent, forKey: .paletteRecent)
        try container.encode(sidebarFocus, forKey: .sidebarFocus)
        try container.encode(sidebarRepositoryOrder, forKey: .sidebarRepositoryOrder)
        try container.encode(sidePanel, forKey: .sidePanel)
        try container.encode(lastSidePanel, forKey: .lastSidePanel)
        try container.encode(sourceControlTree, forKey: .sourceControlTree)
        try container.encodeIfPresent(sidePanelWidth, forKey: .sidePanelWidth)
        try container.encodeIfPresent(projectPanelWidth, forKey: .projectPanelWidth)
        // Written as null when closed, so saving only changes clears it in the file.
        try container.encode(sidebarCard, forKey: .sidebarCard)
    }

    /// The `appearance` section of `url`, or the defaults without one.
    public static func load(_ url: URL) throws -> Appearance {
        let document = try SettingsDocument.read(url)
        guard let section = document.root["appearance"] else { return Appearance() }
        do {
            return try SettingsJSON.decode(Appearance.self, from: section)
        } catch {
            throw SettingsError("appearance", SettingsJSON.describe(error))
        }
    }

    /// Writes the whole section over the file's current one.
    public func save(to url: URL) throws {
        var document = try SettingsDocument.read(url)
        try document.merge("appearance", self)
        try document.write(to: url)
    }

    /// Saves only what changed since `previous`, over what the file holds now,
    /// so another window's changes in between are kept. Returns the appearance
    /// as saved.
    @discardableResult
    public func saveChanges(since previous: Appearance, to url: URL) throws -> Appearance {
        guard let current = try SettingsJSON.object(self) as? [String: Any],
              let old = try SettingsJSON.object(previous) as? [String: Any]
        else { throw SettingsError("appearance", "must be an object") }
        var document = try SettingsDocument.read(url)
        if document.root["appearance"] != nil && !(document.root["appearance"] is [String: Any]) {
            throw SettingsError("appearance", "must be an object")
        }
        var target = document.root["appearance"] as? [String: Any] ?? old
        for (key, value) in current {
            let unchanged = old[key].map { ($0 as AnyObject).isEqual(value) } ?? false
            if !unchanged { target[key] = value }
        }
        let saved: Appearance
        do {
            saved = try SettingsJSON.decode(Appearance.self, from: target)
        } catch {
            throw SettingsError("appearance", SettingsJSON.describe(error))
        }
        document.root["appearance"] = target
        try document.write(to: url)
        return saved
    }
}
