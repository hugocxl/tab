import AppKit
import TabCore

/// The right-sidebar tabs a project shows instead of Files and
/// Source Control.
public enum ProjectRightPanelId {
    public static let threads = "project-threads"
    public static let context = "project-context"
    public static let settings = "project-settings"
    public static let all: Set<String> = [threads, context, settings]
    /// Plugin panels a project keeps: AI Usage.
    public static let allowedPluginPanelIds: Set<String> = ["usage"]
    /// The plugin the project panels list as theirs.
    static let pluginId = PluginId("project")
}

/// What the window remembers for projects beside `AppModel`'s
/// own state, one per model.
@MainActor
final class ProjectViewModel {
    var projectRightPanelFactory: RightPanelFactory?
    var lastProjectSidePanel: String?

    private static let storage = NSMapTable<AppModel, ProjectViewModel>.weakToStrongObjects()

    static func of(_ model: AppModel) -> ProjectViewModel {
        if let existing = storage.object(forKey: model) { return existing }
        let created = ProjectViewModel()
        storage.setObject(created, forKey: model)
        return created
    }
}

/// A project's closed view: its one tab shows the coordinator
/// agent pane, and beside it at most one thread the user inspects.
extension AppModel {
    /// Makes the content of the Threads, Context and Settings tabs; set by
    /// the module that draws them.
    public var projectRightPanelFactory: RightPanelFactory? {
        get { ProjectViewModel.of(self).projectRightPanelFactory }
        set { ProjectViewModel.of(self).projectRightPanelFactory = newValue }
    }

    /// The tab the right sidebar shows in projects, kept apart
    /// from `Appearance.lastSidePanel` so other projects keep theirs.
    public var lastProjectSidePanel: String? {
        get { ProjectViewModel.of(self).lastProjectSidePanel }
        set { ProjectViewModel.of(self).lastProjectSidePanel = newValue }
    }

    public func isProject(_ project: ProjectId) -> Bool {
        state.repository(project)?.isProject == true
    }

    /// The project `pane` is in, if any.
    func project(of pane: PaneId) -> Repository? {
        state.paneRepository(pane).flatMap(state.repository).flatMap { $0.isProject ? $0 : nil }
    }

    /// The coordinator's pane: the pane showing the project's coordinator
    /// conversation, or the first agent pane of the project's tab.
    public func coordinatorPane(in project: ProjectId) -> PaneId? {
        guard let target = state.repository(project), target.isProject else { return nil }
        let panes = target.tabs.first?.panes ?? []
        if let coordinator = projects[project]?.config.coordinatorSession,
           let matched = panes.first(where: { $0.content.agentSession == coordinator }) {
            return matched.id
        }
        return panes.first { PaneKind($0.content) == .agent }?.id
    }

    public func isCoordinatorPane(_ pane: PaneId) -> Bool {
        guard let project = project(of: pane) else { return false }
        return coordinatorPane(in: project.id) == pane
    }

    /// The thread panes open beside the coordinator; at most one by design.
    func projectThreadPanes(in project: ProjectId) -> [PaneId] {
        guard let target = state.repository(project), target.isProject else { return [] }
        let coordinator = coordinatorPane(in: project)
        return target.tabs.flatMap(\.panes).map(\.id).filter { $0 != coordinator }
    }

    /// The conversation of the thread pane open beside the coordinator.
    public func activeProjectThread(in project: ProjectId) -> SessionId? {
        let threads = Set(projectThreadPanes(in: project))
        return state.repository(project)?.tabs.flatMap(\.panes).first {
            threads.contains($0.id) && PaneKind($0.content) == .agent
        }?.content.activitySession
    }

    /// Whether a project may get an agent pane now: only its
    /// coordinator, while its tab shows nothing yet.
    func projectAcceptsCoordinator(_ project: Repository) -> Bool {
        project.isProject && project.tabs.allSatisfy { $0.panes.isEmpty }
    }

    /// Shows the thread `session` beside the coordinator pane, in place of
    /// the thread shown there, so the tab stays `[ Coordinator | Thread ]`.
    @discardableResult
    public func openProjectThread(session: SessionId, provider: TabCore.AgentChatProvider, in project: ProjectId) -> PaneId? {
        guard let target = state.repository(project), target.isProject, target.status == .available else { return nil }
        clearSelectedWorktreeCreation()
        if let shown = state.paneShowing(session) {
            focusPane(shown)
            return shown
        }
        guard let coordinator = coordinatorPane(in: project) else { return nil }
        let replaced = projectThreadPanes(in: project)
        let pane = Pane(content: .agent(session: session, provider: provider))
        guard edit({ state in
            // The server keeps a replaced thread's conversation, so Threads still lists it.
            for old in replaced { try state.detachPane(old) }
            try state.insertSplitPane(after: coordinator, pane, edge: .right)
            try state.focusPane(pane.id)
            state.revealCurrentRepository()
        }) else { return nil }
        for old in replaced { panes.remove(old) }
        connectOnDemand(target.serverId)
        focusActiveContent()
        return pane.id
    }

    /// Closes the thread shown beside the coordinator, keeping its
    /// conversation on the server, and focuses the coordinator.
    public func closeProjectThread(in project: ProjectId) {
        let threads = projectThreadPanes(in: project)
        guard !threads.isEmpty else { return }
        let coordinator = coordinatorPane(in: project)
        guard edit({ state in
            for pane in threads { try state.detachPane(pane) }
            if let coordinator { try state.focusPane(coordinator) }
        }) else { return }
        for pane in threads { panes.remove(pane) }
        focusActiveContent()
    }
}
