import AppKit
import TabCore
import TabProtocol

/// What a sidebar card or one of its panes is doing, by the sidebar's rules.
public enum PluginActivityStatus: Equatable, Sendable {
    case idle
    /// A terminal runs a command, such as a server.
    case running
    case working
    /// Finished a turn you haven't seen.
    case done
    case paused
    case error
    /// Waiting for you: a question or a permission request.
    case blocked

    /// How much the status asks for your eye; higher sorts first.
    public var urgency: Int {
        switch self {
        case .idle: return 0
        case .running: return 2
        case .done: return 3
        case .paused: return 4
        case .working: return 5
        case .error: return 6
        case .blocked: return 7
        }
    }

    init(_ row: ActivityCardData.PaneRow.Status) {
        switch row {
        case .idle, .background: self = .idle
        case .running: self = .running
        case .working, .progress: self = .working
        case .done: self = .done
        case .paused: self = .paused
        case .error: self = .error
        case .blocked: self = .blocked
        }
    }
}

/// One pane of a sidebar card, as plugins see it.
public struct PluginPaneSummary: Equatable {
    public let pane: PaneId
    /// The pane's title as the card's row shows it: an agent's task, a
    /// command, a page or a file.
    public let title: String
    /// What an agent says it is doing, or a shell's folder.
    public let detail: String?
    public let status: PluginActivityStatus
    /// When the current work or wait started, as far as Tab knows.
    public let since: Date?
    /// Whether this is a native agent conversation, which a plugin can show
    /// in its own window with `PluginContext.floatPane(_:)`.
    public let isNativeAgent: Bool
    /// Whether a coding agent runs in it, natively or in a terminal.
    public let isAgent: Bool
    let icon: ActivityCardData.PaneRow.Icon

    /// The glyph the sidebar draws for the pane: a provider's logo, a file
    /// type, a page's favicon or the pane kind's mark.
    @MainActor
    public func image(size: CGFloat, theme: AppTheme) -> NSImage? {
        icon.image(size: size, theme: theme)
    }
}

/// One sidebar card, as plugins see it: a Home tab, a repository or
/// worktree with its tabs, or a project.
public struct PluginCardSummary: Equatable {
    public let target: SidebarListing.Target
    /// The card's title, as the sidebar shows it.
    public let title: String
    /// The section the sidebar lists it under: "Home", a repository's name or "Projects".
    public let group: String
    /// The branch a repository or worktree card is on.
    public let branch: String?
    public let status: PluginActivityStatus
    /// Its panes in reading order; empty for a project, which opens as a whole.
    public let panes: [PluginPaneSummary]
    /// Its computer isn't connected now.
    public let isOffline: Bool
    /// The split layout of the tab the card shows, as Tab's window lays it
    /// out: a Home tab's, or a repository's selected tab's. `nil` for a
    /// project, which opens as a whole.
    public let layout: Layout<PaneId>?
    let icon: ActivityCardData.PaneRow.Icon
    /// What the sidebar draws for the card, for `PluginCardView`.
    let data: ActivityCardData

    /// The pane the card stands for: the most pressing one, else the first.
    public var lead: PluginPaneSummary? {
        panes.max { left, right in
            left.status.urgency != right.status.urgency ? left.status.urgency < right.status.urgency
                : (panes.firstIndex(of: left) ?? 0) > (panes.firstIndex(of: right) ?? 0)
        }
    }

    /// The card's glyph: its lead pane's, or a project's icon.
    @MainActor
    public func image(size: CGFloat, theme: AppTheme) -> NSImage? {
        icon.image(size: size, theme: theme)
    }
}

/// A sidebar card drawn exactly as the sidebar draws it, for a plugin's own
/// window. It takes the first click even in a window that isn't key.
/// `isHighlighted` fills it as the sidebar fills the card it shows.
@MainActor
public final class PluginCardView: NSView {
    public let card: PluginCardSummary
    /// A click on the card, away from its pane rows.
    public var onClick: (() -> Void)?
    /// A click on one of the card's pane rows.
    public var onPaneClick: ((PaneId) -> Void)?
    public var isHighlighted = false {
        didSet { if isHighlighted != oldValue { content.setSelected(isHighlighted) } }
    }
    private let content: SidebarCardView

    public init(card: PluginCardSummary, theme: AppTheme) {
        self.card = card
        content = SidebarCardView(data: card.data, hint: nil)
        super.init(frame: .zero)
        content.theme = theme
        content.onClick = { [weak self] in self?.onClick?() }
        content.onPaneClick = { [weak self] pane in self?.onPaneClick?(pane) }
        addSubview(content)
    }

    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var isFlipped: Bool { true }

    /// The card's height at `width`: its title wraps by width.
    public func height(forWidth width: CGFloat) -> CGFloat {
        if content.frame.width != width { content.setFrameSize(NSSize(width: width, height: content.frame.height)) }
        return content.intrinsicContentSize.height
    }

    public override func layout() {
        super.layout()
        content.frame = bounds
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    public override func mouseDown(with event: NSEvent) {}
    public override func mouseUp(with event: NSEvent) { content.mouseUp(with: event) }
}

/// A pane's content shown in a plugin's window instead of its card. The card
/// shows a placeholder until `end()` is called or the plugin is removed.
@MainActor
public final class FloatingPaneLease {
    public let pane: PaneId
    /// The pane's content view, now in the plugin's container.
    public let view: NSView
    private weak var model: AppModel?
    private let release: (FloatingPaneLease) -> Void
    public private(set) var ended = false
    /// Called once the lease ends, by the plugin or by Tab: the pane closed,
    /// was shown in its card again, or the plugin was removed.
    public var onEnd: (() -> Void)?

    init(pane: PaneId, view: NSView, model: AppModel, release: @escaping (FloatingPaneLease) -> Void) {
        self.pane = pane
        self.view = view
        self.model = model
        self.release = release
    }

    /// Gives the view the keyboard, such as the agent's composer.
    public func focusContent() {
        model?.controller(for: pane)?.focusContent()
    }

    /// Hands the view back to its card.
    public func end() {
        guard !ended else { return }
        ended = true
        release(self)
        let handler = self.onEnd
        self.onEnd = nil
        handler?()
    }
}

extension AppModel {
    /// The sidebar's cards in its order, whatever its name filter: Home tabs
    /// and repositories by computer, then projects.
    public var pluginCards: [PluginCardSummary] {
        let builder = SidebarListingBuilder(
            state: state, appearance: appearance, servers: settings.servers, query: "",
            gitRepositories: Set(state.repositories.map(\.id).filter { shownGit($0)?.isRepository ?? false }),
            projectSnapshots: projects
        )
        let listing = builder.build()
        var cards: [PluginCardSummary] = []
        for host in listing.hosts {
            for entry in host.terminals {
                guard let repository = state.repository(entry.repository),
                      let tab = repository.tabs.first(where: { $0.id == entry.tab }) else { continue }
                let data = ActivityCardData.make(repository: repository, tab: tab, primary: false, model: self)
                cards.append(card(.tab(entry.tab), data: data, group: "Home", panes: tab.panes, layout: laidOutLayout(of: tab)))
            }
            for group in host.openGroups ?? host.groups {
                guard let root = state.repository(group.repository) else { continue }
                for entry in group.cards {
                    guard let repository = state.repository(entry.repository), !repository.tabs.isEmpty else { continue }
                    let data = ActivityCardData.make(repository: repository, tab: nil, primary: entry.primary, model: self)
                    let selected = state.window.selectedTab[repository.id]
                    let shown = repository.tabs.first { $0.id == selected } ?? repository.tabs.first
                    cards.append(card(.repository(entry.repository), data: data, group: title(of: root),
                                      panes: repository.tabs.flatMap(\.panes), layout: shown.map { laidOutLayout(of: $0) }))
                }
            }
        }
        for id in listing.projects {
            guard let repository = state.repository(id) else { continue }
            let data = ActivityCardData.project(repository: repository, showsHost: hasMultipleHostsConfigured, model: self)
            cards.append(card(.repository(id), data: data, group: "Projects", panes: [], layout: nil))
        }
        return cards
    }

    private func card(_ target: SidebarListing.Target, data: ActivityCardData, group: String, panes: [Pane],
                      layout: Layout<PaneId>?) -> PluginCardSummary {
        let natives = Set(panes.compactMap { pane -> PaneId? in
            if case .agent = pane.content { return pane.id } else { return nil }
        })
        let rows: [PluginPaneSummary] = panes.isEmpty ? [] : data.panes.map { row -> PluginPaneSummary in
            let isAgent: Bool
            if case .agent = row.icon { isAgent = true } else { isAgent = false }
            return PluginPaneSummary(pane: row.id, title: row.title, detail: row.detail, status: PluginActivityStatus(row.status),
                                     since: row.workingSince, isNativeAgent: natives.contains(row.id), isAgent: isAgent, icon: row.icon)
        }
        let status = rows.map(\.status).max { $0.urgency < $1.urgency } ?? data.panes.first.map { PluginActivityStatus($0.status) } ?? .idle
        let icon = data.lead?.icon ?? data.panes.first?.icon ?? .symbol(.layers)
        var drawn = data
        drawn.selected = false
        return PluginCardSummary(target: target, title: data.title, group: group, branch: data.branch, status: status,
                                 panes: rows, isOffline: data.offline, layout: layout, icon: icon, data: drawn)
    }

    /// Whether a plugin shows `pane` in its own window now.
    func isPaneFloating(_ pane: PaneId) -> Bool {
        plugins.isPaneFloating(pane)
    }

    /// The panes plugins show in their own windows now, which count as on screen.
    var floatingPanes: Set<PaneId> { plugins.floatingPanes }

    /// Selects `pane`'s repository and tab, focuses it and brings the window forward.
    public func revealPane(_ pane: PaneId) {
        let wasFloating = isPaneFloating(pane)
        plugins.endFloating(pane)
        focusPane(pane)
        NSApp.activate()
        presenter?.bringToFront()
        // The card takes the view back on the next layout; give it the keyboard then.
        if wasFloating {
            DispatchQueue.main.async { [weak self] in self?.controller(for: pane)?.focusContent() }
        }
    }

    /// Selects a sidebar card and brings the window forward.
    public func revealCard(_ target: SidebarListing.Target) {
        select(target)
        NSApp.activate()
        presenter?.bringToFront()
    }

    /// Adds files to a native agent pane's composer draft, as a drop would.
    /// False when `pane` isn't a native agent pane.
    @discardableResult
    public func attachFiles(_ urls: [URL], toAgent pane: PaneId) -> Bool {
        guard let agent = controller(for: pane) as? AgentPaneController else { return false }
        agent.attachFiles(urls)
        return true
    }
}
