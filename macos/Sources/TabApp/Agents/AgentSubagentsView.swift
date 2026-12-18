import AppKit
import TabProtocol
import TabCore

/// Agents the conversation's agent started, at the end of the conversation, so work in the
/// background stays visible after the turn ends: a "Ran 3 agents" line that folds the list,
/// then a bordered box of one row per agent. Running agents show what they do and for how
/// long; finished ones stay with their outcome until the next prompt or until dismissed.
/// A row opens to list the agent's steps under it, in place.
@MainActor
final class AgentSubagentsView: ThemedView, AgentSubagentStepsObserver {
    /// Reveals the transcript's tool row that started an agent.
    var onReveal: ((String) -> Void)?
    /// Stops one running agent or background task, leaving the conversation running.
    var onStop: ((AgentSubagent) -> Void)?
    /// The list changed height: `true` when the user opened or closed something, so the
    /// pane keeps what they look at in place rather than following the end.
    var onResize: ((Bool) -> Void)?
    /// Reads the agents' steps; rows open only with one.
    var steps: AgentSubagentStepsStore? {
        didSet { steps?.addObserver(self) }
    }
    var workspaceRoot: String? {
        didSet { for row in rowViews.values { row.workspaceRoot = workspaceRoot } }
    }
    /// Whether the provider can stop one task; running rows offer Stop only then.
    var canStop = false {
        didSet { if oldValue != canStop { for row in rowViews.values { row.canStop = canStop } } }
    }
    /// Agents whose Stop was pressed and that still run, so their rows say "Stopping…"
    /// before the snapshot marks them `stopRequested`.
    private(set) var stopping: Set<String> = []
    static let headerHeight: CGFloat = 26
    private static let headerGap: CGFloat = 4
    private let header = AgentSubagentsHeader()
    private let box = AgentPanelBox()
    private var subagents: [AgentSubagent] = []
    private var rowViews: [String: AgentSubagentRow] = [:]
    private var dividers: [NSView] = []
    /// Finished agents the user dismissed in this pane.
    private var dismissed: Set<String> = []
    /// Agents whose steps are open, by agent ID.
    private(set) var expanded: Set<String> = []
    /// The list is folded under its header line.
    private(set) var collapsed = false
    private var latest: [AgentSubagent] = []
    /// A row is opening or closing, which reports its own resize.
    private var toggling = false

    /// The agents on show: running ones, then finished ones not dismissed.
    var shown: [AgentSubagent] { subagents }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        header.onPress = { [weak self] in self?.toggleCollapsed() }
        addSubview(header)
        addSubview(box)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Agents")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var preferredHeight: CGFloat {
        guard !subagents.isEmpty else { return 0 }
        guard !collapsed else { return Self.headerHeight }
        return Self.headerHeight + Self.headerGap + subagents.reduce(0) { $0 + (rowViews[$1.id]?.preferredHeight ?? AgentSubagentRow.headerHeight) }
    }

    /// Reuses each agent's row, so progress updates leave its spinner running.
    func update(_ subagents: [AgentSubagent]) {
        latest = subagents
        dismissed.formIntersection(subagents.map(\.id))
        stopping.formIntersection(subagents.filter { $0.status == .running && $0.stopRequested != true }.map(\.id))
        let visible = subagents.filter { $0.status == .running } + subagents.filter { $0.status != .running && !dismissed.contains($0.id) }
        guard visible != self.subagents else { return }
        let structureChanged = visible.map(\.id) != self.subagents.map(\.id)
        self.subagents = visible
        isHidden = visible.isEmpty
        let ids = Set(visible.map(\.id))
        for (id, row) in rowViews where !ids.contains(id) {
            row.expanded = false
            row.removeFromSuperview()
            rowViews[id] = nil
        }
        expanded.formIntersection(ids)
        for subagent in visible {
            let row = rowViews[subagent.id] ?? makeRow()
            rowViews[subagent.id] = row
            if row.superview == nil { box.addSubview(row) }
            row.stopping = stopping.contains(subagent.id)
            row.show(subagent)
        }
        while dividers.count < max(0, visible.count - 1) {
            let divider = NSView()
            divider.wantsLayer = true
            box.addSubview(divider)
            dividers.append(divider)
        }
        while dividers.count > max(0, visible.count - 1) { dividers.removeLast().removeFromSuperview() }
        header.show(Self.summary(visible), collapsed: collapsed, theme: theme)
        applyDividerColor()
        if structureChanged { needsLayout = true }
    }

    /// "Running 2 agents" while any runs, else "Ran 3 agents"; background shells are tasks.
    static func summary(_ agents: [AgentSubagent]) -> String {
        let shells = agents.filter { $0.agentType == "Shell" }.count
        let count = agents.count
        let noun = shells == count ? (count == 1 ? "task" : "tasks")
            : shells == 0 ? (count == 1 ? "agent" : "agents") : "agents and tasks"
        return (agents.contains { $0.status == .running } ? "Running" : "Ran") + " \(count) " + noun
    }

    /// Opens or closes an agent's steps.
    func toggle(_ id: String) {
        guard let row = rowViews[id], row.canExpand else { return }
        toggling = true
        row.expanded.toggle()
        toggling = false
        if row.expanded { expanded.insert(id) } else { expanded.remove(id) }
        if collapsed, row.expanded { collapsed = false; header.show(Self.summary(subagents), collapsed: false, theme: theme) }
        needsLayout = true
        onResize?(true)
    }

    func toggleCollapsed() {
        collapsed.toggle()
        header.show(Self.summary(subagents), collapsed: collapsed, theme: theme)
        needsLayout = true
        onResize?(true)
    }

    /// Asks to stop `id`, showing "Stopping…" at once.
    func stop(_ id: String) {
        guard canStop, let agent = latest.first(where: { $0.id == id }), agent.status == .running,
              agent.stopRequested != true, !stopping.contains(id) else { return }
        stopping.insert(id)
        if let row = rowViews[id] { row.stopping = true; row.show(agent) }
        onStop?(agent)
    }

    /// The stop request failed: the row offers Stop again.
    func stopFailed(_ id: String) {
        guard stopping.remove(id) != nil, let row = rowViews[id], let agent = row.subagent else { return }
        row.stopping = false
        row.show(agent)
    }

    func dismiss(_ id: String) {
        dismissed.insert(id)
        let previous = preferredHeight
        update(latest)
        if preferredHeight != previous { onResize?(true) }
    }

    func subagentStepsDidChange(_ toolUseID: String) {
        guard let row = rowViews.values.first(where: { $0.subagent?.toolUseID == toolUseID && $0.expanded }) else { return }
        let previous = row.preferredHeight
        row.refreshSteps()
        guard row.preferredHeight != previous, !toggling else { return }
        needsLayout = true
        onResize?(false)
    }

    private func makeRow() -> AgentSubagentRow {
        let row = AgentSubagentRow()
        row.steps = steps
        row.workspaceRoot = workspaceRoot
        row.onToggle = { [weak self] id in self?.toggle(id) }
        row.onPress = { [weak self] id in self?.onReveal?(id) }
        row.onDismiss = { [weak self] id in self?.dismiss(id) }
        row.onStop = { [weak self] id in self?.stop(id) }
        row.canStop = canStop
        row.apply(theme)
        return row
    }

    override func layout() {
        super.layout()
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.headerHeight)
        box.isHidden = collapsed || subagents.isEmpty
        let top = Self.headerHeight + Self.headerGap
        box.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
        var y: CGFloat = 0
        for (index, subagent) in subagents.enumerated() {
            guard let row = rowViews[subagent.id] else { continue }
            if index > 0, dividers.indices.contains(index - 1) {
                dividers[index - 1].frame = NSRect(x: 0, y: y, width: bounds.width, height: 1)
            }
            let height = row.preferredHeight
            row.frame = NSRect(x: 0, y: y, width: bounds.width, height: height)
            y += height
        }
    }

    private func applyDividerColor() {
        for divider in dividers { divider.layer?.backgroundColor = theme.fg(alpha: 0.08).cgColor }
    }

    override func themeDidChange() {
        appearance = theme.nsAppearance
        box.theme = theme
        header.show(Self.summary(subagents), collapsed: collapsed, theme: theme)
        applyDividerColor()
        for row in rowViews.values { row.apply(theme) }
    }
}

/// "Ran 3 agents ›": folds the agents' box, as a disclosure would.
@MainActor
final class AgentSubagentsHeader: NSView {
    var onPress: (() -> Void)?
    private let label = makeLabel("", font: AgentPanelMetrics.titleFont)
    private let chevron = NSImageView()
    private var color = NSColor.secondaryLabelColor
    private var hovered = false { didSet { if hovered != oldValue { label.textColor = hovered ? color.withAlphaComponent(1) : color } } }
    private var tracking: NSTrackingArea?
    var text: String { label.stringValue }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for view in [label, chevron] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ text: String, collapsed: Bool, theme: AppTheme) {
        label.stringValue = text
        color = theme.fgDim
        label.textColor = color
        chevron.image = (collapsed ? AppIcon.chevronRight : AppIcon.chevronDown).image(size: 10, color: theme.fgDim)
        setAccessibilityLabel(text)
        setAccessibilityExpanded(!collapsed)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = min(label.singleLineWidth, max(0, bounds.width - 20))
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 0, y: floor((bounds.height - height) / 2), width: width, height: height)
        chevron.frame = NSRect(x: label.frame.maxX + 3, y: floor((bounds.height - 12) / 2), width: 12, height: 12)
    }

    /// Only the words and chevron press, not the empty line beside them.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return local.x <= chevron.frame.maxX + 4 && bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?()
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}

/// One agent: a spinner or its outcome, what it was asked to do and a chevron, what it's
/// doing now or how it ended, and how much it has done for how long. Pressing it lists
/// the agent's steps under it.
@MainActor
final class AgentSubagentRow: NSView {
    /// Opens or closes the agent's steps, by its ID.
    var onToggle: ((String) -> Void)?
    /// Reveals the tool row that started the agent.
    var onPress: ((String) -> Void)?
    var onDismiss: ((String) -> Void)?
    /// Asks to stop the running agent, by its ID.
    var onStop: ((String) -> Void)?
    var steps: AgentSubagentStepsStore?
    var workspaceRoot: String? { didSet { stepsList.workspaceRoot = workspaceRoot } }
    /// Whether its provider can stop one agent; running rows offer Stop only then.
    var canStop = false { didSet { if oldValue != canStop, let subagent { show(subagent) } } }
    /// Stop was pressed; the agent hasn't been marked `stopRequested` yet.
    var stopping = false
    /// Its steps show under it.
    var expanded = false {
        didSet {
            guard expanded != oldValue else { return }
            updateStepsInterest()
            refreshSteps()
            if let subagent { show(subagent) }
        }
    }
    static let headerHeight: CGFloat = 40
    /// Below the last step of an open row.
    private static let stepsBottom: CGFloat = 10
    private static func width(of text: String, like label: NSTextField) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: label.font ?? AgentPanelMetrics.detailFont]).width) + 4
    }

    /// Below this, the activity hides rather than show a word and an ellipsis.
    static let minimumActivityWidth: CGFloat = 56
    private static let iconX = AgentPanelMetrics.inset + AgentPanelMetrics.iconX
    private static let textX = AgentPanelMetrics.inset + AgentPanelMetrics.textX
    /// A spinning ring while it runs, then its outcome, as the notice's icon draws them.
    private let icon = NoticeIcon()
    private let title = makeLabel("", font: AgentPanelMetrics.titleFont)
    private let chevron = NSImageView()
    private let activity = makeLabel("", font: AgentPanelMetrics.detailFont)
    private let stats = makeLabel("", font: AgentPanelMetrics.metaFont)
    private let close = AgentIconButton(icon: .close, label: "Dismiss", iconSize: 13)
    /// Stops a running agent; the same button the queue's and finished rows end with.
    let stopButton = AgentIconButton(icon: .square, label: "Stop", iconSize: 10)
    private let stepsList = AgentSubagentStepsList(frame: .zero)
    private(set) var subagent: AgentSubagent?
    /// The agent whose steps this row told the store it shows.
    private var shownSteps: String?
    private var theme: AppTheme = .shared
    private var hovered = false { didSet { if hovered != oldValue { updateHover() } } }
    private var tracking: NSTrackingArea?
    private var ticking = false

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        icon.glyphSize = AgentPanelMetrics.glyphSize
        title.lineBreakMode = .byTruncatingTail
        activity.lineBreakMode = .byTruncatingTail
        close.onPress = { [weak self] in
            guard let id = self?.subagent?.id else { return }
            self?.onDismiss?(id)
        }
        stopButton.onPress = { [weak self] in
            guard let id = self?.subagent?.id else { return }
            self?.onStop?(id)
        }
        stepsList.isHidden = true
        for view in [icon, title, chevron, activity, stats, close, stopButton, stepsList] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var running: Bool { subagent?.status == .running }
    /// Stop was asked for, here or by the snapshot, and the agent still runs.
    var isStopping: Bool { running && (stopping || subagent?.stopRequested == true) }
    /// Whether it has steps to list: an agent the transcript knows by its tool call.
    var canExpand: Bool { subagent?.toolUseID != nil && steps != nil }
    var preferredHeight: CGFloat {
        guard expanded, canExpand else { return Self.headerHeight }
        return Self.headerHeight + stepsList.preferredHeight + Self.stepsBottom
    }
    /// The steps as they show, for tests and VoiceOver.
    var stepLines: [AgentSubagentStepsList.Line] { stepsList.lines }

    func show(_ subagent: AgentSubagent) {
        let changedAgent = self.subagent?.toolUseID != subagent.toolUseID
        self.subagent = subagent
        if changedAgent { updateStepsInterest() }
        title.stringValue = subagent.description
        let type = subagent.agentType.map { $0 + " · " } ?? ""
        switch subagent.status {
        case .running:
            activity.stringValue = type + (subagent.activity ?? (subagent.background ? "Working in the background" : "Starting"))
        case .completed: activity.stringValue = type + (subagent.activity.map { "Done · " + $0 } ?? "Done")
        case .failed: activity.stringValue = type + (subagent.activity.map { "Failed · " + $0 } ?? "Failed")
        case .stopped: activity.stringValue = type + "Stopped"
        }
        close.isHidden = running
        // A running agent offers Stop where its provider can stop one; once asked, the
        // row says "Stopping…" until the provider reports it ended.
        stopButton.isHidden = !running || !canStop || onStop == nil
        stopButton.isEnabled = !isStopping
        stopButton.toolTip = isStopping ? "Stopping…" : "Stop this \(subagent.agentType == "Shell" ? "task" : "agent"); the conversation keeps going"
        stopButton.setAccessibilityLabel(isStopping ? "Stopping" : "Stop \(subagent.description)")
        chevron.isHidden = !canExpand
        refreshStats()
        updateTicking()
        let what = subagent.agentType == "Shell" ? "output" : "steps"
        toolTip = [subagent.agentType.map { "\($0) agent" }, subagent.description, subagent.activity,
                   canExpand ? (expanded ? "Click to hide its \(what)" : "Click to show its \(what)") : nil].compactMap { $0 }.joined(separator: "\n")
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
        setAccessibilityLabel("\(subagent.description), \(activity.stringValue), \(stats.stringValue)")
        setAccessibilityExpanded(expanded)
        apply(theme)
        needsLayout = true
    }

    /// Tells the store whether this row shows its agent's steps, so they're read while open.
    private func updateStepsInterest() {
        let wanted = expanded ? subagent?.toolUseID : nil
        guard wanted != shownSteps else { return }
        if let shownSteps { steps?.hide(shownSteps) }
        shownSteps = wanted
        if let wanted { steps?.show(wanted) }
    }

    /// Shows the steps the store has now.
    func refreshSteps() {
        stepsList.isHidden = !expanded || !canExpand
        guard expanded, let id = subagent?.toolUseID else { return }
        stepsList.update(steps?.state(id), isShell: subagent?.agentType == "Shell", theme: theme)
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTicking()
        // A row taken off screen stops asking for reads; one put back asks again.
        if window == nil, let shownSteps { steps?.hide(shownSteps); self.shownSteps = nil }
        else if window != nil { updateStepsInterest() }
    }

    /// How much the agent did and for how long; a running agent's time counts up.
    private func refreshStats() {
        guard let subagent else { return }
        var parts: [String] = []
        // Stopping takes the place of the stats, which stay readable at any width.
        if isStopping { parts.append("Stopping…") } else {
            // "Working in the background" already says so while it has nothing newer to report.
            if subagent.background, !(running && subagent.activity == nil) { parts.append("Background") }
            if let uses = subagent.toolUses, uses > 0 { parts.append(uses == 1 ? "1 tool" : "\(uses) tools") }
            if let tokens = subagent.tokens, tokens > 0 { parts.append(Self.tokens(tokens)) }
        }
        if let started = subagent.startedAt {
            let end = subagent.status == .running ? Date() : subagent.finishedAt ?? Date()
            parts.append(AgentTurnTime.seconds(end.timeIntervalSince(started)))
        }
        let text = parts.joined(separator: " · ")
        // In a narrow row the time alone stays, leaving the task's name the room.
        statsTime = parts.last ?? ""
        fullStats = text
        let shown = compactStats ? statsTime : text
        guard stats.stringValue != shown else { return }
        stats.stringValue = shown
        needsLayout = true
    }

    private var fullStats = ""
    private var statsTime = ""
    /// The stats show only the time: the full line would squeeze the task's name.
    private var compactStats = false

    private func updateTicking() {
        let wants = running && subagent?.startedAt != nil && window != nil
        guard wants != ticking else { return }
        ticking = wants
        if wants { AgentSecondTicker.shared.subscribe(self) { [weak self] in self?.refreshStats() } }
        else { AgentSecondTicker.shared.unsubscribe(self) }
    }

    private static func tokens(_ count: Int) -> String {
        count >= 1_000_000 ? String(format: "%.1fM tokens", Double(count) / 1_000_000)
            : count >= 1_000 ? "\(count / 1_000)k tokens" : "\(count) tokens"
    }

    func apply(_ theme: AppTheme) {
        self.theme = theme
        let failed = subagent?.status == .failed
        title.textColor = theme.fg
        activity.textColor = failed ? theme.danger : theme.fgDim
        stats.textColor = theme.fgMuted
        chevron.image = (expanded ? AppIcon.chevronDown : AppIcon.chevronRight).image(size: 10, color: theme.fgDim)
        close.chatTheme = theme
        stopButton.chatTheme = theme
        stopButton.alphaValue = isStopping ? 0.4 : 1
        icon.theme = theme
        switch subagent?.status {
        case .completed: (icon.icon, icon.color) = (.icon(.circleCheck), theme.success)
        case .failed: (icon.icon, icon.color) = (.icon(.circleX), theme.danger)
        case .stopped: (icon.icon, icon.color) = (.icon(.minusCircle), theme.fgDim)
        case .running, nil: (icon.icon, icon.color) = (.spinner, theme.fgDim)
        }
        if expanded, let id = subagent?.toolUseID {
            stepsList.update(steps?.state(id), isShell: subagent?.agentType == "Shell", theme: theme)
        }
        updateHover()
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    /// Only the row's own line highlights and presses; the steps under it are text.
    private func inHeader(_ event: NSEvent) -> Bool { convert(event.locationInWindow, from: nil).y < Self.headerHeight }
    override func mouseEntered(with event: NSEvent) { hovered = inHeader(event) }
    override func mouseMoved(with event: NSEvent) { hovered = inHeader(event) }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override var acceptsFirstResponder: Bool { subagent != nil }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    override func keyDown(with event: NSEvent) { interpretKeyEvents([event]) }
    override func insertNewline(_ sender: Any?) { _ = accessibilityPerformPress() }
    override func insertText(_ insertString: Any) {
        if insertString as? String == " " { _ = accessibilityPerformPress() }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard window?.firstResponder === self else { return }
        theme.accent.withAlphaComponent(0.7).setStroke()
        let radius = AgentPanelMetrics.rowRadius
        let ring = NSBezierPath(roundedRect: NSRect(x: 2, y: 2, width: bounds.width - 4, height: Self.headerHeight - 4),
                                xRadius: radius, yRadius: radius)
        ring.lineWidth = 2
        ring.stroke()
    }
    override func mouseDown(with event: NSEvent) {
        guard inHeader(event) else { return super.mouseDown(with: event) }
        window?.makeFirstResponder(self)
        _ = accessibilityPerformPress()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let subagent else { return nil }
        let menu = NSMenu()
        if canExpand {
            let what = subagent.agentType == "Shell" ? "Output" : "Steps"
            menu.addItem(ClosureMenuItem(expanded ? "Hide \(what)" : "Show \(what)") { [weak self] in self?.onToggle?(subagent.id) })
        }
        if let toolUseID = subagent.toolUseID {
            menu.addItem(ClosureMenuItem("Show in Conversation") { [weak self] in self?.onPress?(toolUseID) })
        }
        if subagent.status != .running {
            menu.addItem(ClosureMenuItem("Dismiss") { [weak self] in self?.onDismiss?(subagent.id) })
        } else if !stopButton.isHidden, !isStopping {
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem("Stop") { [weak self] in self?.onStop?(subagent.id) })
        }
        return menu.items.isEmpty ? nil : menu
    }

    /// Opens or closes the agent's steps; with none to show, reveals its tool row.
    override func accessibilityPerformPress() -> Bool {
        guard let subagent else { return false }
        if canExpand, let onToggle { onToggle(subagent.id); return true }
        guard let toolUseID = subagent.toolUseID, let onPress else { return false }
        onPress(toolUseID)
        return true
    }

    private func updateHover() {
        layer?.backgroundColor = nil
        hoverFill.isHidden = !(hovered && subagent != nil)
        hoverFill.layer?.backgroundColor = theme.fg(alpha: 0.04).cgColor
    }

    private lazy var hoverFill: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.isHidden = true
        addSubview(view, positioned: .below, relativeTo: nil)
        return view
    }()

    override func layout() {
        super.layout()
        let metrics = AgentPanelMetrics.self
        let lineHeight = Self.headerHeight
        hoverFill.frame = NSRect(x: 0, y: 0, width: bounds.width, height: lineHeight)
        func centered(_ label: NSTextField) -> CGFloat { floor((lineHeight - ceil(label.intrinsicContentSize.height)) / 2) }
        icon.frame = NSRect(x: Self.iconX, y: floor((lineHeight - metrics.iconSide) / 2), width: metrics.iconSide, height: metrics.iconSide)
        var right = bounds.width - Self.iconX
        for button in [close, stopButton] where !button.isHidden {
            // The same button the queue's rows end with.
            right = bounds.width - 9 - 26
            button.frame = NSRect(x: right, y: floor((lineHeight - 26) / 2), width: 26, height: 26)
            right -= 6
        }
        // Full stats when the task's name still fits beside them, else the time alone.
        let chevronRoom: CGFloat = chevron.isHidden ? 0 : 16
        let titleRoom = right - Self.textX - metrics.textGap - chevronRoom
        let compact = fullStats != statsTime && titleRoom - Self.width(of: fullStats, like: stats) < min(title.singleLineWidth, titleRoom * 0.6)
        if compact != compactStats {
            compactStats = compact
            stats.stringValue = compact ? statsTime : fullStats
        }
        stats.isHidden = stats.stringValue.isEmpty
        if !stats.isHidden {
            let width = stats.singleLineWidth
            right -= width
            stats.frame = NSRect(x: right, y: centered(stats), width: width, height: ceil(stats.intrinsicContentSize.height))
            right -= metrics.textGap
        }
        let x = Self.textX
        // The task names the row, so it keeps its whole width first; what the agent is doing
        // takes what's left, and goes (to the tooltip) when too little is left to read.
        // A failed agent's status keeps a readable share, since it says what went wrong.
        let available = max(0, right - x - chevronRoom)
        let failed = subagent?.status == .failed
        let titleWidth = min(title.singleLineWidth, failed ? max(available * 0.5, available - activity.singleLineWidth - metrics.textGap) : available)
        title.frame = NSRect(x: x, y: centered(title), width: titleWidth, height: ceil(title.intrinsicContentSize.height))
        chevron.frame = NSRect(x: title.frame.maxX + 2, y: floor((lineHeight - 12) / 2), width: 12, height: 12)
        let activityX = x + titleWidth + chevronRoom + metrics.textGap
        activity.isHidden = right - activityX < Self.minimumActivityWidth
        activity.frame = NSRect(x: activityX, y: centered(activity), width: max(0, right - activityX),
                                height: ceil(activity.intrinsicContentSize.height))
        // The steps hang under the title, their corners in the icon's column.
        stepsList.frame = NSRect(x: Self.iconX + 2, y: lineHeight, width: max(0, bounds.width - Self.iconX - 2 - 16),
                                 height: stepsList.isHidden ? 0 : stepsList.preferredHeight)
    }
}
