import Foundation

public struct WindowBounds: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    func validate() throws {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0 else {
            throw AppError.invalidState("window bounds must be finite with positive width and height")
        }
    }
}

/// What the window shows and remembers about focus.
public struct WindowState: Codable, Equatable, Sendable {
    public internal(set) var activePane: PaneId?
    /// Panes in the order they were last focused, most recent last.
    public internal(set) var focusHistory: [PaneId]
    public internal(set) var currentRepository: RepositoryId
    public internal(set) var selectedTab: [RepositoryId: TabId]
    public internal(set) var bounds: WindowBounds?
    /// The workspace filtering the sidebar.
    public internal(set) var workspace: WorkspaceId?
    /// The fixed Remote Servers workspace filters the sidebar instead.
    public internal(set) var remoteServers: Bool
    /// New Terminal in Repository makes a new worktree rather than opening a
    /// checkout, as the user last chose.
    public internal(set) var newTerminalInWorktree: Bool
    /// The pane each tab shows alone here, if one is zoomed.
    public internal(set) var zoomed: [TabId: PaneId]

    init(currentRepository: RepositoryId) {
        activePane = nil
        focusHistory = []
        self.currentRepository = currentRepository
        selectedTab = [:]
        bounds = nil
        workspace = nil
        remoteServers = false
        newTerminalInWorktree = false
        zoomed = [:]
    }

    enum CodingKeys: String, CodingKey {
        // Saved under the name from before folders were called repositories.
        case activePane, focusHistory, currentRepository = "currentProject", selectedTab, bounds, workspace
        case remoteServers, newTerminalInWorktree, zoomed
    }

    /// What versions 0.200 to 0.204 wrote, still read.
    private enum RenamedKeys: String, CodingKey { case currentRepository }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        activePane = try container.decodeIfPresent(PaneId.self, forKey: .activePane)
        focusHistory = try container.value(.focusHistory, [])
        currentRepository = try container.decodeIfPresent(RepositoryId.self, forKey: .currentRepository)
            ?? decoder.container(keyedBy: RenamedKeys.self).decode(RepositoryId.self, forKey: .currentRepository)
        selectedTab = try container.value(.selectedTab, [:])
        bounds = try container.decodeIfPresent(WindowBounds.self, forKey: .bounds)
        workspace = try container.decodeIfPresent(WorkspaceId.self, forKey: .workspace)
        remoteServers = try container.value(.remoteServers, false)
        newTerminalInWorktree = try container.value(.newTerminalInWorktree, false)
        zoomed = try container.value(.zoomed, [:])
    }

    mutating func activate(_ pane: PaneId?) {
        activePane = pane
        guard let pane else { return }
        focusHistory.removeAll { $0 == pane }
        focusHistory.append(pane)
    }
}

/// A client-owned group of top-level repositories; groups may overlap.
public struct Workspace: Codable, Equatable, Sendable, Identifiable {
    public var id: WorkspaceId
    public var name: String
    public var repositories: Set<RepositoryId>

    public init(id: WorkspaceId = WorkspaceId(), name: String, repositories: Set<RepositoryId> = []) {
        self.id = id
        self.name = name
        self.repositories = repositories
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(WorkspaceId.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        repositories = try container.decodeIfPresent(Set<RepositoryId>.self, forKey: .repositories)
            ?? container.value(.renamedRepositories, [])
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(repositories.sorted(), forKey: .repositories)
    }

    enum CodingKeys: String, CodingKey {
        // Saved under the names from before folders were called repositories; `renamed…` is
        // what versions 0.200 to 0.204 wrote, still read.
        case id, name, repositories = "projects", renamedRepositories = "repositories"
    }
}
