import AppKit
import TabCore
import TabProtocol

/// The icons a project can show beside its name.
public enum ProjectIconCatalog {
    public static let choices: [(id: String, icon: AppIcon, label: String)] = [
        (AppIcon.layers.rawValue, .layers, "Layers"),
        (AppIcon.sparkles.rawValue, .sparkles, "Sparkles"),
        (AppIcon.brain.rawValue, .brain, "Brain"),
        (AppIcon.lightbulb.rawValue, .lightbulb, "Light bulb"),
        (AppIcon.star.rawValue, .star, "Star"),
        (AppIcon.globe.rawValue, .globe, "Globe"),
        (AppIcon.code.rawValue, .code, "Code"),
        (AppIcon.cpu.rawValue, .cpu, "Chip"),
        (AppIcon.database.rawValue, .database, "Database"),
        (AppIcon.listTodo.rawValue, .listTodo, "To-do list"),
        (AppIcon.folder.rawValue, .folder, "Folder"),
        (AppIcon.terminal.rawValue, .terminal, "Terminal"),
    ]

    /// The icon `name` stands for; layers when it names none of the choices.
    public static func icon(for name: String?) -> AppIcon {
        guard let name else { return .layers }
        if let choice = choices.first(where: { $0.id == name }) { return choice.icon }
        if let direct = AppIcon(rawValue: name), choices.contains(where: { $0.icon == direct }) { return direct }
        return .layers
    }
}

/// What the project panels ask of the window.
@MainActor
public struct ProjectPanelCallbacks {
    /// Opens a thread's agent pane.
    public var openThread: @MainActor (ProjectThread, RepositoryId) -> Void
    /// Opens a lane's thread in its worktree's tab.
    public var openLane: @MainActor (ProjectThread, RepositoryId) -> Void
    /// The name a repository shows in the sidebar, for lane labels.
    public var repositoryName: @MainActor (RepositoryId) -> String?
    /// The thread whose pane is in front for the project, if any.
    public var activeThread: @MainActor (RepositoryId) -> SessionId?
    /// A panel read or changed the project.
    public var onSnapshotUpdated: @MainActor (RepositoryId, ProjectSnapshot) -> Void
    /// Asks to delete the project, with the window's confirmation.
    public var onRequestDeleteProject: @MainActor (RepositoryId) -> Void
    /// Brings the project's settings panel to the front.
    public var onOpenSettingsPanel: @MainActor () -> Void

    public init(openThread: @escaping @MainActor (ProjectThread, RepositoryId) -> Void = { _, _ in },
                openLane: @escaping @MainActor (ProjectThread, RepositoryId) -> Void = { _, _ in },
                repositoryName: @escaping @MainActor (RepositoryId) -> String? = { _ in nil },
                activeThread: @escaping @MainActor (RepositoryId) -> SessionId? = { _ in nil },
                onSnapshotUpdated: @escaping @MainActor (RepositoryId, ProjectSnapshot) -> Void = { _, _ in },
                onRequestDeleteProject: @escaping @MainActor (RepositoryId) -> Void = { _ in },
                onOpenSettingsPanel: @escaping @MainActor () -> Void = {}) {
        self.openThread = openThread
        self.openLane = openLane
        self.repositoryName = repositoryName
        self.activeThread = activeThread
        self.onSnapshotUpdated = onSnapshotUpdated
        self.onRequestDeleteProject = onRequestDeleteProject
        self.onOpenSettingsPanel = onOpenSettingsPanel
    }
}

/// Makes the right-sidebar panels of a project.
public enum ProjectPanelRegistry {
    public static let threadsId = "project-threads"
    public static let settingsId = "project-settings"
    public static let panelIds = [threadsId, settingsId]

    /// The panel for `id`, or nil when it is not one of the project panels.
    @MainActor
    public static func makePanel(id: String, model: AppModel, callbacks: ProjectPanelCallbacks) -> RightPanelContent? {
        switch id {
        case threadsId: return ProjectThreadsPanelContent(model: model, callbacks: callbacks)
        case settingsId: return ProjectSettingsPanelContent(model: model, callbacks: callbacks)
        default: return nil
        }
    }
}
