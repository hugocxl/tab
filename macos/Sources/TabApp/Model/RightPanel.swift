import AppKit
import TabCore

/// Width constraints shared by the right sidebar shell and its plugins.
public enum RightPanelMetrics {
    public static let defaultWidth: CGFloat = 300
    /// A project's Threads pane holds the thread it opens, so it starts wider.
    public static let threadsDefaultWidth: CGFloat = 460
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
    /// Project tab with AI Usage, else every active plugin's, in order.
    public var rightSidebarPanels: [RightPanelDescriptor] {
        guard currentRepository.isProject else { return plugins.sidebarPanels }
        let own = [
            RightPanelDescriptor(id: ProjectRightPanelId.settings, pluginId: ProjectRightPanelId.pluginId, title: "Project",
                                 icon: .settings, order: 10),
        ]
        let kept = plugins.sidebarPanels.filter { ProjectRightPanelId.allowedPluginPanelIds.contains($0.id) }
        return (own + kept).sorted { $0.order < $1.order }
    }

    /// All left-sidebar footer buttons contributed by active plugins, in order.
    public var sidebarFooterItems: [PluginSidebarFooterItem] {
        plugins.sidebarFooterItems
    }

    /// The panel open on the right, if the repository shown now offers it. A
    /// project opens and closes its right sidebar apart from other repositories.
    public var rightPanel: String? {
        guard activeTab?.zoomed == nil else { return nil }
        let id = currentRepository.isProject ? projectSidePanel : appearance.sidePanel.panelId
        return id.flatMap { offersRightPanel($0) ? $0 : nil }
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
    /// project's choice is kept apart from other repositories'.
    public func selectRightPanel(_ panelId: String) {
        guard offersRightPanel(panelId) else { return }
        guard rightPanel != panelId else { return }
        if activeTab?.zoomed != nil { toggleZoom() }
        rightSidebarShowingEmpty = false
        if currentRepository.isProject {
            projectSidePanel = panelId
            lastProjectSidePanel = panelId
        } else {
            updateAppearance { appearance in
                appearance.sidePanel = .panel(panelId)
                appearance.lastSidePanel = .panel(panelId)
            }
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
        if currentRepository.isProject { projectSidePanel = nil } else { updateAppearance { $0.sidePanel = .none } }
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

    /// The right sidebar's width, remembered across launches.
    public func rightPanelWidth(_ panelId: String? = nil) -> CGFloat {
        Self.clampedPanelWidth(appearance.sidePanelWidth.map { CGFloat($0) } ?? RightPanelMetrics.defaultWidth)
    }

    public func setRightPanelWidth(_ panelId: String?, _ width: CGFloat) {
        let width = Double(Self.clampedPanelWidth(width).rounded())
        updateAppearance { $0.sidePanelWidth = width }
        notify(.panel)
    }

    /// The width of a project's Threads pane, remembered across launches.
    public var threadsPaneWidth: CGFloat {
        Self.clampedPanelWidth(appearance.projectPanelWidth.map { CGFloat($0) } ?? RightPanelMetrics.threadsDefaultWidth)
    }

    public func setThreadsPaneWidth(_ width: CGFloat) {
        let width = Double(Self.clampedPanelWidth(width).rounded())
        updateAppearance { $0.projectPanelWidth = width }
        notify(.panel)
    }

    private static func clampedPanelWidth(_ width: CGFloat) -> CGFloat {
        min(max(width, RightPanelMetrics.minimumWidth), RightPanelMetrics.maximumWidth)
    }
}
