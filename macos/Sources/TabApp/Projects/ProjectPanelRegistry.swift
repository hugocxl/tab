import AppKit
import TabCore
import TabProtocol

/// The icons a coordinated project can show beside its name.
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

/// What the coordinated project panels ask of the window.
@MainActor
public struct ProjectPanelCallbacks {
    /// Opens a thread's agent pane.
    public var openThread: @MainActor (CoordinatedProjectThread, ProjectId) -> Void
    /// The thread whose pane is in front for the project, if any.
    public var activeThread: @MainActor (ProjectId) -> SessionId?
    /// A panel read or changed the project.
    public var onSnapshotUpdated: @MainActor (ProjectId, CoordinatedProjectSnapshot) -> Void
    /// Asks to delete the project, with the window's confirmation.
    public var onRequestDeleteProject: @MainActor (ProjectId) -> Void
    /// Brings the project's settings panel to the front.
    public var onOpenSettingsPanel: @MainActor () -> Void

    public init(openThread: @escaping @MainActor (CoordinatedProjectThread, ProjectId) -> Void = { _, _ in },
                activeThread: @escaping @MainActor (ProjectId) -> SessionId? = { _ in nil },
                onSnapshotUpdated: @escaping @MainActor (ProjectId, CoordinatedProjectSnapshot) -> Void = { _, _ in },
                onRequestDeleteProject: @escaping @MainActor (ProjectId) -> Void = { _ in },
                onOpenSettingsPanel: @escaping @MainActor () -> Void = {}) {
        self.openThread = openThread
        self.activeThread = activeThread
        self.onSnapshotUpdated = onSnapshotUpdated
        self.onRequestDeleteProject = onRequestDeleteProject
        self.onOpenSettingsPanel = onOpenSettingsPanel
    }
}

/// Makes the right-sidebar panels of a coordinated project.
public enum ProjectPanelRegistry {
    public static let threadsId = "project-threads"
    public static let contextId = "project-context"
    public static let settingsId = "project-settings"
    public static let panelIds = [threadsId, contextId, settingsId]

    /// The panel for `id`, or nil when it is not one of the project panels.
    @MainActor
    public static func makePanel(id: String, model: AppModel, callbacks: ProjectPanelCallbacks) -> RightPanelContent? {
        switch id {
        case threadsId: return ProjectThreadsPanelContent(model: model, callbacks: callbacks)
        case contextId: return ProjectContextPanelContent(model: model, callbacks: callbacks)
        case settingsId: return ProjectSettingsPanelContent(model: model, callbacks: callbacks)
        default: return nil
        }
    }
}
