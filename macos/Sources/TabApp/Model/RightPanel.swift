import AppKit
import TabCore

/// Width constraints shared by the right sidebar shell and its plugins.
public enum RightPanelMetrics {
    public static let defaultWidth: CGFloat = 300
    /// A project's sidebar holds the thread it opens, so it starts wider.
    public static let projectDefaultWidth: CGFloat = 460
    public static let minimumWidth: CGFloat = 220
    public static let maximumWidth: CGFloat = 900
}

/// Metadata for a right-sidebar tab provided by an active plugin.
public struct RightPanelDescriptor: Equatable, Identifiable, Sendable {
    public let id: String
    public let pluginId: PluginId
    public let title: String
    public let icon: AppIcon
    public let shortcut: ShortcutId?
    public let order: Int

    public init(
        id: String,
        pluginId: PluginId,
        title: String,
        icon: AppIcon,
        shortcut: ShortcutId? = nil,
        order: Int = 100
    ) {
        self.id = id
        self.pluginId = pluginId
        self.title = title
        self.icon = icon
        self.shortcut = shortcut
        self.order = order
    }
}

/// A right panel's content. The shell draws the sidebar's top row and
/// resize handle; the content fills the rest, its footer row included.
@MainActor
public protocol RightPanelContent: AnyObject {
    var panelId: String { get }
    var view: NSView { get }
    /// The current repository changed while the panel shows.
    func currentRepositoryDidChange(_ repository: Repository?)
    func didShow()
    func didHide()
    func focusContent()
}

/// Makes a panel's content, or `nil` when no plugin provides `panelId`.
public typealias RightPanelFactory = @MainActor (String, AppModel) -> RightPanelContent?

extension AppModel {
    /// The right sidebar's tabs for the repository shown now: a project's
    /// Threads and Project tabs with AI Usage, else every
    /// active plugin's, in order.
    public var rightSidebarPanels: [RightPanelDescriptor] {
        guard currentRepository.isProject else { return plugins.sidebarPanels }
        let own = [
            RightPanelDescriptor(id: ProjectRightPanelId.threads, pluginId: ProjectRightPanelId.pluginId, title: "Threads",
                                 icon: .conversation, order: 10),
            RightPanelDescriptor(id: ProjectRightPanelId.settings, pluginId: ProjectRightPanelId.pluginId, title: "Project",
                                 icon: .settings, order: 20),
        ]
        let kept = plugins.sidebarPanels.filter { ProjectRightPanelId.allowedPluginPanelIds.contains($0.id) }
        return (own + kept).sorted { $0.order < $1.order }
    }

    /// All left-sidebar footer buttons contributed by active plugins, in order.
    public var sidebarFooterItems: [PluginSidebarFooterItem] {
        plugins.sidebarFooterItems
    }

    /// The panel open on the right, if the repository shown now offers it.
    public var rightPanel: String? {
        guard activeTab?.zoomed == nil, let id = appearance.sidePanel.panelId else { return nil }
        return shownRightPanel(for: id)
    }

    /// What the right sidebar shows for the stored `id` in the repository shown
    /// now. A project shows its own tab in place of Files or
    /// Source Control, and another repository its last regular one in place of
    /// a project's, so each kind keeps the tab it last showed.
    private func shownRightPanel(for id: String) -> String? {
        if currentRepository.isProject {
            let offered = Set(rightSidebarPanels.map(\.id))
            if offered.contains(id) { return id }
            if let last = lastProjectSidePanel, offered.contains(last) { return last }
            return ProjectRightPanelId.threads
        }
        if ProjectRightPanelId.all.contains(id) {
            let regular = plugins.sidebarPanels
            if let last = appearance.lastSidePanel.panelId, regular.contains(where: { $0.id == last }) { return last }
            return regular.first?.id
        }
        return offersRightPanel(id) ? id : nil
    }

    /// Whether the repository shown now has `panelId` as a right-sidebar tab.
    private func offersRightPanel(_ panelId: String) -> Bool {
        if currentRepository.isProject { return rightSidebarPanels.contains { $0.id == panelId } }
        if ProjectRightPanelId.all.contains(panelId) { return false }
        return plugins.sidebarPanel(panelId) != nil || rightPanelFactory != nil
    }

    /// Whether the right sidebar is visible (either showing a plugin panel or
    /// the empty state when no plugins are installed).
    public var rightSidebarVisible: Bool {
        guard activeTab?.zoomed == nil else { return false }
        if rightPanel != nil { return true }
        return rightSidebarShowingEmpty && rightSidebarPanels.isEmpty
    }

    /// Opens the right sidebar on `panelId`, or closes it when `panelId` shows.
    public func toggleRightPanel(_ panelId: String) {
        guard offersRightPanel(panelId) else { return }
        if rightPanel == panelId {
            closeRightSidebar()
        } else {
            selectRightPanel(panelId)
        }
    }

    /// Shows `panelId` in the right sidebar, opening it when it is closed. A
    /// project's choice is remembered apart, leaving the tab
    /// other repositories reopen on as it was.
    public func selectRightPanel(_ panelId: String) {
        guard offersRightPanel(panelId) else { return }
        guard rightPanel != panelId else { return }
        if activeTab?.zoomed != nil { toggleZoom() }
        rightSidebarShowingEmpty = false
        let isProject = currentRepository.isProject
        if isProject { lastProjectSidePanel = panelId }
        updateAppearance { appearance in
            appearance.sidePanel = .panel(panelId)
            if !isProject { appearance.lastSidePanel = .panel(panelId) }
        }
        rightPanelAwaitingFocus = panelId
        notify(.panel)
    }

    /// Gives the keyboard to `panelId` if opening it asked for that; the shell
    /// calls this once the panel's content is in the window.
    public func focusRightPanelIfRequested(_ panelId: String) {
        guard rightPanelAwaitingFocus == panelId else { return }
        rightPanelAwaitingFocus = nil
        rightPanelContent(panelId)?.focusContent()
    }

    /// Hides the right sidebar, or shows it again on the tab it last showed
    /// (or the empty state when no plugins are installed).
    public func toggleRightSidebar() {
        if rightSidebarVisible {
            closeRightSidebar()
            return
        }
        let available = rightSidebarPanels
        if available.isEmpty && rightPanelFactory == nil {
            if activeTab?.zoomed != nil { toggleZoom() }
            rightSidebarShowingEmpty = true
            notify(.panel)
            return
        }
        let last = currentRepository.isProject ? lastProjectSidePanel : appearance.lastSidePanel.panelId
        if let last, offersRightPanel(last) {
            selectRightPanel(last)
        } else if let first = available.first {
            selectRightPanel(first.id)
        }
    }

    public func closeRightSidebar() {
        rightPanelAwaitingFocus = nil
        rightSidebarShowingEmpty = false
        updateAppearance { $0.sidePanel = .none }
        notify(.panel)
    }

    /// The content of `panelId`, made once while its plugin stays active.
    public func rightPanelContent(_ panelId: String) -> RightPanelContent? {
        if let existing = rightPanels[panelId] { return existing }
        let content: RightPanelContent?
        if ProjectRightPanelId.all.contains(panelId) {
            content = projectRightPanelFactory?(panelId, self)
                ?? ProjectPanelRegistry.makePanel(id: panelId, model: self, callbacks: defaultProjectPanelCallbacks)
        } else {
            content = plugins.makePanelContent(panelId) ?? rightPanelFactory?(panelId, self)
        }
        if let content {
            rightPanels[panelId] = content
        }
        return content
    }

    /// Connects the built-in project right-sidebar panels to this model.
    private var defaultProjectPanelCallbacks: ProjectPanelCallbacks {
        ProjectPanelCallbacks(
            openThread: { [weak self] thread, repository in
                self?.openProjectThread(session: thread.id, provider: thread.provider, in: repository)
            },
            openLane: { [weak self] thread, repository in
                guard let self, let lane = thread.lanes.first else { return }
                if self.openProjectLane(session: thread.id, provider: thread.provider, lane: lane, project: repository) == nil {
                    self.openProjectThread(session: thread.id, provider: thread.provider, in: repository)
                }
            },
            repositoryName: { [weak self] id in self?.state.repository(id)?.name },
            activeThread: { [weak self] repository in
                self?.activeProjectThread(in: repository)
            },
            onSnapshotUpdated: { [weak self] repository, snapshot in
                guard let self else { return }
                self.projects[repository] = snapshot
                self.notify(.state)
                self.notify(.activity)
            },
            onRequestDeleteProject: { [weak self] repository in
                self?.confirmDeleteProject(repository)
            },
            onOpenSettingsPanel: { [weak self] in
                self?.selectRightPanel(ProjectRightPanelId.settings)
            }
        )
    }

    /// The right panel's width, remembered across launches.
    /// The right sidebar's width: a project's and every other repository's
    /// are kept apart, since a project's holds a conversation.
    public func rightPanelWidth(_ panelId: String? = nil) -> CGFloat {
        let width = currentRepository.isProject
            ? appearance.projectPanelWidth.map { CGFloat($0) } ?? RightPanelMetrics.projectDefaultWidth
            : appearance.sidePanelWidth.map { CGFloat($0) } ?? RightPanelMetrics.defaultWidth
        return min(max(width, RightPanelMetrics.minimumWidth), RightPanelMetrics.maximumWidth)
    }

    public func setRightPanelWidth(_ panelId: String?, _ width: CGFloat) {
        let width = Double(min(max(width, RightPanelMetrics.minimumWidth), RightPanelMetrics.maximumWidth).rounded())
        let isProject = currentRepository.isProject
        updateAppearance { appearance in
            if isProject { appearance.projectPanelWidth = width } else { appearance.sidePanelWidth = width }
        }
        notify(.panel)
    }
}
