import AppKit
import TabProtocol

/// Hears when an agent's steps were read again.
@MainActor
protocol AgentSubagentStepsObserver: AnyObject {
    func subagentStepsDidChange(_ toolUseID: String)
}

/// The steps of the agents a conversation started, read from the server while a row or
/// tool call shows them open, and read again when the agent reports new ones. Rows and
/// tool calls of the same agent share one read.
@MainActor
final class AgentSubagentStepsStore {
    typealias Fetch = (String) async throws -> AgentSubagentSteps
    enum State: Equatable {
        case loading
        case loaded(AgentSubagentSteps)
        case failed(String)
    }

    var fetch: Fetch?
    private(set) var states: [String: State] = [:]
    /// How many reads went to the server, by agent.
    private(set) var fetchCounts: [String: Int] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    /// Agents whose steps changed while a read was in flight: one more read follows it.
    private var pending: Set<String> = []
    /// Agents whose cached steps are older than what the server reported.
    private var stale: Set<String> = []
    /// How many open rows or tool calls show each agent's steps.
    private var shown: [String: Int] = [:]
    private var agents: [String: AgentSubagent] = [:]
    private var observers: [Weak] = []
    /// A shell's output has no revision to follow, so an open running shell reads again on a beat.
    private var shellRefresh: Timer?

    private struct Weak { weak var observer: AgentSubagentStepsObserver? }

    func state(_ toolUseID: String) -> State? { states[toolUseID] }
    func agent(_ toolUseID: String) -> AgentSubagent? { agents[toolUseID] }
    func isShown(_ toolUseID: String) -> Bool { (shown[toolUseID] ?? 0) > 0 }

    func addObserver(_ observer: AgentSubagentStepsObserver) {
        observers.removeAll { $0.observer == nil || $0.observer === observer }
        observers.append(Weak(observer: observer))
    }

    /// A row or tool call opened `toolUseID`'s steps: reads them unless they are current.
    func show(_ toolUseID: String) {
        shown[toolUseID, default: 0] += 1
        switch states[toolUseID] {
        case nil, .failed?: reload(toolUseID)
        case .loaded? where stale.contains(toolUseID): reload(toolUseID)
        default: break
        }
        updateShellRefresh()
    }

    /// A row or tool call closed `toolUseID`'s steps; what was read stays for the next time.
    func hide(_ toolUseID: String) {
        guard let count = shown[toolUseID] else { return }
        shown[toolUseID] = count > 1 ? count - 1 : nil
        updateShellRefresh()
    }

    /// Takes the conversation's latest listing of agents and reads the steps of open ones
    /// that changed: a new content revision, a new count for an agent without revisions,
    /// or the agent finishing.
    func update(_ listing: [AgentSubagent]) {
        for agent in listing {
            guard let id = agent.toolUseID else { continue }
            let previous = agents[id]
            agents[id] = agent
            guard let previous, states[id] != nil else { continue }
            let finished = previous.status == .running && agent.status != .running
            let changed = agent.stepsRevision.map { $0 != previous.stepsRevision } ?? (agent.steps != previous.steps)
            guard changed || finished else { continue }
            stale.insert(id)
            if isShown(id) { reload(id) }
        }
        updateShellRefresh()
    }

    func reload(_ toolUseID: String) {
        guard let fetch else { return }
        guard tasks[toolUseID] == nil else { pending.insert(toolUseID); return }
        if states[toolUseID] == nil {
            states[toolUseID] = .loading
            notify(toolUseID)
        }
        stale.remove(toolUseID)
        fetchCounts[toolUseID, default: 0] += 1
        tasks[toolUseID] = Task { [weak self] in
            let result: Result<AgentSubagentSteps, Error>
            do { result = .success(try await fetch(toolUseID)) } catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            self.tasks[toolUseID] = nil
            switch result {
            case .success(let steps): self.states[toolUseID] = .loaded(steps)
            case .failure(let error):
                // Steps already shown stay; the next change reads them again.
                if case .loaded? = self.states[toolUseID] { self.stale.insert(toolUseID) }
                else { self.states[toolUseID] = .failed(error.localizedDescription) }
            }
            self.notify(toolUseID)
            if self.pending.remove(toolUseID) != nil { self.reload(toolUseID) }
        }
    }

    private func notify(_ toolUseID: String) {
        observers.removeAll { $0.observer == nil }
        for entry in observers { entry.observer?.subagentStepsDidChange(toolUseID) }
    }

    private func updateShellRefresh() {
        let shells = shown.keys.filter { agents[$0]?.agentType == "Shell" && agents[$0]?.status == .running }
        guard shells.isEmpty == (shellRefresh != nil) else { return }
        shellRefresh?.invalidate()
        shellRefresh = shells.isEmpty ? nil : Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for id in self.shown.keys where self.agents[id]?.agentType == "Shell" && self.agents[id]?.status == .running {
                    self.reload(id)
                }
            }
        }
    }

    /// Stops every read; the pane is closing.
    func cancel() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        pending.removeAll()
        shellRefresh?.invalidate()
        shellRefresh = nil
    }
}

/// An agent's steps as a quiet list hung under the row that opened them, one line each:
/// what it did, dimmed, then on what, as Claude's own apps list them. A shell shows the
/// end of its output instead. Each line keeps its whole text in its tooltip.
@MainActor
final class AgentSubagentStepsList: NSView {
    struct Line: Equatable {
        var title: String
        var detail: String
        /// How the step ended when not plainly, such as Failed; `failed` colors it.
        var status: String?
        var failed = false
    }

    static let lineHeight: CGFloat = 24
    /// The newest steps shown; older ones are counted in a note above them.
    static let maxLines = 60
    /// The most lines of a shell's output shown.
    static let outputLines = 14
    private static let outputLineHeight = ceil(NSLayoutManager().defaultLineHeight(for: AppFont.mono(12)))

    var workspaceRoot: String?
    private(set) var lines: [Line] = []
    private(set) var note: String?
    private(set) var message: String?
    private(set) var output: String?
    private var messageIsError = false
    private var lineViews: [AgentSubagentStepLine] = []
    private let noteLabel = makeLabel("", font: AgentPanelMetrics.detailFont)
    private let messageLabel = makeLabel("", font: AgentPanelMetrics.detailFont)
    private let outputLabel = NSTextField(wrappingLabelWithString: "")
    private var theme = AppTheme.shared

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        outputLabel.font = AppFont.mono(12)
        outputLabel.isSelectable = true
        outputLabel.lineBreakMode = .byTruncatingTail
        outputLabel.cell?.wraps = false
        messageLabel.lineBreakMode = .byTruncatingTail
        for view in [noteLabel, messageLabel, outputLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            view.isHidden = true
            addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
        setAccessibilityLabel("Steps")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(_ state: AgentSubagentStepsStore.State?, isShell: Bool, theme: AppTheme) {
        self.theme = theme
        lines = []
        note = nil
        message = nil
        output = nil
        messageIsError = false
        switch state {
        case nil, .loading?:
            message = isShell ? "Reading its output…" : "Reading its steps…"
        case .failed(let error)?:
            message = error
            messageIsError = true
        case .loaded(let steps)?:
            if isShell {
                output = Self.outputTail(steps.items, theme: theme)
                if output?.isEmpty != false { output = nil; message = "No output yet." }
            } else {
                let all = Self.lines(steps.items, root: workspaceRoot)
                lines = Array(all.suffix(Self.maxLines))
                let hidden = all.count - lines.count + (steps.earlierSteps ?? 0) + (steps.omittedSteps ?? 0)
                if hidden > 0 { note = hidden == 1 ? "1 earlier step isn't shown" : "\(hidden) earlier steps aren't shown" }
                if all.isEmpty {
                    message = steps.unavailable == true ? "This agent's steps weren't saved."
                        : "No steps yet. They appear here as the agent works."
                }
            }
        }
        render()
    }

    /// The steps as lines: tool calls by name and target, thoughts by title, prose by its
    /// first line. The prompt the agent was given is the row's own title, so it's left out.
    static func lines(_ items: [AgentChatItem], root: String?) -> [Line] {
        items.compactMap { item in
            if item.kind == .user { return nil }
            if let tool = item.tool {
                let status = AgentToolRowPresentation.status(item)
                let failed = AgentToolRowPresentation.indicatesFailure(tool, status: status)
                let note: String? = switch status {
                case .failed, .denied: failed ? (status == .denied ? "Denied" : "Failed") : nil
                case .interrupted: "Interrupted"
                case .running: "Running"
                case .completed: failed ? "Failed" : nil
                }
                return Line(title: AgentToolPresentation.displayName(tool),
                            detail: AgentToolPresentation.operation(tool, root: root) ?? "", status: note, failed: failed)
            }
            if AgentReasoningPresentation.isReasoning(item) {
                return Line(title: AgentReasoningPresentation.title(item), detail: "")
            }
            let text = firstLine(item.text)
            guard !text.isEmpty else { return nil }
            return item.kind == .assistant ? Line(title: "", detail: text) : Line(title: text, detail: "")
        }
    }

    private static func firstLine(_ text: String) -> String {
        let line = text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 240 ? String(trimmed.prefix(239)) + "…" : trimmed
    }

    /// The last lines of a shell's output, as the terminal printed them.
    static func outputTail(_ items: [AgentChatItem], theme: AppTheme) -> String? {
        guard let output = items.last(where: { $0.tool?.output?.isEmpty == false })?.tool?.output else { return nil }
        let text = AgentToolText.terminalText(output, theme: theme, terminal: true).string
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var tail = Array(lines.suffix(outputLines + 1))
        while tail.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { tail.removeLast() }
        return tail.suffix(outputLines).joined(separator: "\n")
    }

    /// The list's height: its note, lines, output or message.
    var preferredHeight: CGFloat {
        var height: CGFloat = 0
        if note != nil { height += Self.lineHeight }
        height += CGFloat(lines.count) * Self.lineHeight
        if let output { height += CGFloat(output.split(separator: "\n", omittingEmptySubsequences: false).count) * Self.outputLineHeight + 8 }
        if message != nil { height += Self.lineHeight }
        return height
    }

    private func render() {
        while lineViews.count < lines.count {
            let view = AgentSubagentStepLine()
            lineViews.append(view)
            addSubview(view)
        }
        while lineViews.count > lines.count { lineViews.removeLast().removeFromSuperview() }
        for (view, line) in zip(lineViews, lines) { view.show(line, theme: theme) }
        noteLabel.isHidden = note == nil
        noteLabel.stringValue = note ?? ""
        noteLabel.textColor = theme.fgMuted
        messageLabel.isHidden = message == nil
        messageLabel.stringValue = message ?? ""
        messageLabel.toolTip = message
        messageLabel.textColor = messageIsError ? theme.danger : theme.fgDim
        outputLabel.isHidden = output == nil
        outputLabel.stringValue = output ?? ""
        outputLabel.textColor = theme.fg(alpha: 0.78)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        var y: CGFloat = 0
        func place(_ label: NSTextField) {
            let height = ceil(label.intrinsicContentSize.height)
            label.frame = NSRect(x: 0, y: y + floor((Self.lineHeight - height) / 2), width: bounds.width, height: height)
            y += Self.lineHeight
        }
        if !noteLabel.isHidden { place(noteLabel) }
        for view in lineViews {
            view.frame = NSRect(x: 0, y: y, width: bounds.width, height: Self.lineHeight)
            y += Self.lineHeight
        }
        if let output {
            let height = CGFloat(output.split(separator: "\n", omittingEmptySubsequences: false).count) * Self.outputLineHeight
            outputLabel.frame = NSRect(x: 0, y: y + 4, width: bounds.width, height: height)
            y += height + 8
        }
        if !messageLabel.isHidden { place(messageLabel) }
    }
}

/// One step: a hairline corner tying it to the row above, its name dimmed, then its target.
@MainActor
final class AgentSubagentStepLine: NSView {
    static let textX: CGFloat = 22
    private let title = makeLabel("", font: AgentPanelMetrics.titleFont)
    private let detail = makeLabel("", font: AgentPanelMetrics.titleFont)
    private let status = makeLabel("", font: AgentPanelMetrics.titleFont)
    private var cornerColor = NSColor.clear

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingTail
        for view in [title, detail, status] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ line: AgentSubagentStepsList.Line, theme: AppTheme) {
        title.stringValue = line.title
        detail.stringValue = line.detail
        status.stringValue = line.status ?? ""
        title.textColor = theme.fgDim
        detail.textColor = line.title.isEmpty ? theme.fg(alpha: 0.78) : theme.fg
        status.textColor = line.failed ? theme.danger : theme.fgMuted
        title.isHidden = line.title.isEmpty
        detail.isHidden = line.detail.isEmpty
        status.isHidden = status.stringValue.isEmpty
        cornerColor = theme.fg(alpha: 0.18)
        let spoken = [line.title, line.detail, line.status ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
        toolTip = spoken
        setAccessibilityLabel(spoken)
        needsLayout = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // A corner from the line's top to its middle, then toward the text.
        let path = NSBezierPath()
        let x: CGFloat = 6.5, mid = floor(bounds.midY) + 0.5
        path.move(to: NSPoint(x: x, y: 2))
        path.line(to: NSPoint(x: x, y: mid - 4))
        path.appendArc(withCenter: NSPoint(x: x + 4, y: mid - 4), radius: 4, startAngle: 180, endAngle: 90, clockwise: true)
        path.line(to: NSPoint(x: Self.textX - 6, y: mid))
        path.lineWidth = 1
        cornerColor.setStroke()
        path.stroke()
    }

    override func layout() {
        super.layout()
        let gap = AgentPanelMetrics.textGap
        var x = Self.textX
        let right = bounds.width
        func centered(_ label: NSTextField) -> CGFloat { floor((bounds.height - ceil(label.intrinsicContentSize.height)) / 2) }
        let statusWidth = status.isHidden ? 0 : status.singleLineWidth
        // The name keeps its width first, up to half the line; the target takes the rest.
        if !title.isHidden {
            let width = min(title.singleLineWidth, max(0, (right - x) * (detail.isHidden ? 1 : 0.5)))
            title.frame = NSRect(x: x, y: centered(title), width: width, height: ceil(title.intrinsicContentSize.height))
            x += width + gap
        }
        let statusRoom = statusWidth > 0 ? statusWidth + gap : 0
        if !detail.isHidden {
            let width = max(0, min(detail.singleLineWidth, right - x - statusRoom))
            detail.frame = NSRect(x: x, y: centered(detail), width: width, height: ceil(detail.intrinsicContentSize.height))
            x += width + gap
        }
        if !status.isHidden {
            status.frame = NSRect(x: min(x, right - statusWidth), y: centered(status), width: statusWidth,
                                  height: ceil(status.intrinsicContentSize.height))
        }
    }
}
