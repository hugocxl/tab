import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A card the width of the composer, floating over the conversation: content such as
/// a question or queued prompts on a plain material, a control on glass.
class AgentPanelCard: UIView {
    let glass: UIVisualEffectView
    var content: UIView { glass.contentView }

    init(glass isControl: Bool = false) {
        glass = UIVisualEffectView(effect: isControl ? UIGlassEffect() : UIBlurEffect(style: .systemThickMaterial))
        super.init(frame: .zero)
        glass.cornerConfiguration = .uniformCorners(radius: .fixed(22))
        glass.clipsToBounds = true
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}

/// What went wrong with the last command, or a rate-limit stop with an Auto-Resume action.
final class AgentNoticeView: AgentPanelCard {
    var onAction: (() -> Void)?
    private let row = UIStackView()
    private let label = UILabel()
    private let actionButton = UIButton(configuration: .glass())

    init() {
        super.init()
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .systemRed
        label.numberOfLines = 3
        actionButton.configuration?.buttonSize = .small
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionButton.addAction(UIAction { [weak self] _ in self?.onAction?() }, for: .primaryActionTriggered)
        actionButton.isHidden = true
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10
        row.addArrangedSubview(label)
        row.addArrangedSubview(actionButton)
        row.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows `message` with an optional trailing action button; nil hides the card. Returns whether anything changed.
    @discardableResult
    func show(_ message: String?, actionTitle: String? = nil, actionEnabled: Bool = true, isWarning: Bool = false) -> Bool {
        let color: UIColor = isWarning ? .secondaryLabel : .systemRed
        let buttonHidden = actionTitle == nil
        let changed = label.text != message
            || isHidden != (message == nil)
            || actionButton.configuration?.title != actionTitle
            || actionButton.isHidden != buttonHidden
            || actionButton.isEnabled != actionEnabled
            || label.textColor != color
        guard changed else { return false }
        label.text = message
        label.textColor = color
        actionButton.configuration?.title = actionTitle
        actionButton.isHidden = buttonHidden
        actionButton.isEnabled = actionEnabled
        isHidden = message == nil
        return true
    }
}

/// The prompts waiting for the agent, styled like the conversation's text,
/// each with a menu to edit, move, send now or remove it. While the queue is
/// paused, a header says so with Resume.
final class AgentQueueView: AgentPanelCard {
    var onEdit: ((AgentQueuedPrompt) -> Void)?
    var onRemove: ((AgentQueuedPrompt) -> Void)?
    var onDeliver: ((AgentQueuedPrompt) -> Void)?
    var onMoveEarlier: ((AgentQueuedPrompt) -> Void)?
    var onResume: (() -> Void)?
    private static let visibleRows = 4
    private let header = UIStackView()
    private let resume = UIButton(configuration: .glass())
    private let scroll = UIScrollView()
    private let rows = UIStackView()
    private var scrollHeight: NSLayoutConstraint!
    private var signature = ""
    private var rowViews: [String: QueuedPromptRow] = [:]

    init() {
        super.init()
        isHidden = true
        let title = UILabel()
        title.text = "Paused · Queued prompts wait until you resume"
        title.font = .preferredFont(forTextStyle: .footnote)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = .secondaryLabel
        title.numberOfLines = 2
        resume.configuration?.title = "Resume"
        resume.configuration?.buttonSize = .small
        resume.setContentHuggingPriority(.required, for: .horizontal)
        resume.addAction(UIAction { [weak self] _ in self?.onResume?() }, for: .primaryActionTriggered)
        header.addArrangedSubview(title)
        header.addArrangedSubview(resume)
        header.alignment = .center
        header.spacing = 8
        header.isLayoutMarginsRelativeArrangement = true
        header.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 0)

        rows.axis = .vertical
        rows.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(rows)
        scroll.showsVerticalScrollIndicator = true

        let stack = UIStackView(arrangedSubviews: [header, scroll])
        stack.axis = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        scrollHeight = scroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            rows.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            rows.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            rows.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            scrollHeight,
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows `prompts`; returns whether anything changed. Each prompt keeps
    /// its row, so focus and an open menu survive updates.
    @discardableResult
    func update(_ prompts: [AgentQueuedPrompt], paused: Bool, enabled: Bool,
                earlier: (AgentQueuedPrompt) -> AgentQueuedPrompt?) -> Bool {
        let signature = prompts.map { "\($0.id):\($0.revision):\($0.state)" }.joined(separator: ",") + "|\(paused)|\(enabled)"
        guard self.signature != signature else { return false }
        self.signature = signature
        isHidden = prompts.isEmpty
        header.isHidden = !paused
        resume.isEnabled = enabled
        let ids = Set(prompts.map(\.id))
        for (id, row) in rowViews where !ids.contains(id) {
            row.removeFromSuperview()
            rowViews[id] = nil
        }
        for (index, prompt) in prompts.enumerated() {
            let row = rowViews[prompt.id] ?? makeRow()
            rowViews[prompt.id] = row
            row.show(prompt, canMoveEarlier: earlier(prompt) != nil, enabled: enabled)
            if rows.arrangedSubviews.firstIndex(of: row) != index { rows.insertArrangedSubview(row, at: index) }
        }
        rows.layoutIfNeeded()
        let rowHeight = rows.arrangedSubviews.first?.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height ?? 44
        scrollHeight.constant = rowHeight * CGFloat(min(prompts.count, Self.visibleRows))
        return true
    }

    private func makeRow() -> QueuedPromptRow {
        let row = QueuedPromptRow()
        row.onDeliver = { [weak self] prompt in self?.onDeliver?(prompt) }
        row.onEdit = { [weak self] prompt in self?.onEdit?(prompt) }
        row.onMoveEarlier = { [weak self] prompt in self?.onMoveEarlier?(prompt) }
        row.onRemove = { [weak self] prompt in self?.onRemove?(prompt) }
        return row
    }
}

/// One queued prompt: its text, its state, and a menu of what can be done with it.
private final class QueuedPromptRow: UIStackView {
    var onDeliver: ((AgentQueuedPrompt) -> Void)?
    var onEdit: ((AgentQueuedPrompt) -> Void)?
    var onMoveEarlier: ((AgentQueuedPrompt) -> Void)?
    var onRemove: ((AgentQueuedPrompt) -> Void)?
    private let icon = UIImageView(image: UIImage(systemName: "clock.arrow.circlepath"))
    private let text = UILabel()
    private let detail = UILabel()
    private let more = UIButton(configuration: .plain())

    init() {
        super.init(frame: .zero)
        icon.tintColor = .tertiaryLabel
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        text.font = .preferredFont(forTextStyle: .body)
        text.adjustsFontForContentSizeCategory = true
        text.lineBreakMode = .byTruncatingTail
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.font = .preferredFont(forTextStyle: .footnote)
        detail.adjustsFontForContentSizeCategory = true
        detail.setContentHuggingPriority(.required, for: .horizontal)
        detail.setContentCompressionResistancePriority(.required, for: .horizontal)
        more.configuration?.image = UIImage(systemName: "ellipsis.circle")
        more.showsMenuAsPrimaryAction = true
        more.accessibilityLabel = "Queued prompt actions"
        more.setContentHuggingPriority(.required, for: .horizontal)
        for view in [icon, text, detail, more] { addArrangedSubview(view) }
        alignment = .center
        spacing = 8
        isLayoutMarginsRelativeArrangement = true
        directionalLayoutMargins = NSDirectionalEdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 0)
        heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        isAccessibilityElement = false
    }

    required init(coder: NSCoder) { fatalError("not used") }

    func show(_ prompt: AgentQueuedPrompt, canMoveEarlier: Bool, enabled: Bool) {
        let needsReview = prompt.state == .uncertain || prompt.state == .failed
        let files = prompt.attachments.count
        let filesText = files == 0 ? "" : files == 1 ? "1 attachment" : "\(files) attachments"
        text.text = prompt.text.isEmpty ? filesText : AgentAssistantCitation.plainText(prompt.text).replacingOccurrences(of: "\n", with: " ")
        switch prompt.state {
        case .delivering:
            detail.text = "Sending…"
            detail.textColor = .secondaryLabel
        case .uncertain, .failed:
            detail.text = "Needs review"
            detail.textColor = .systemOrange
        case .queued:
            detail.text = prompt.text.isEmpty ? nil : filesText.isEmpty ? nil : filesText
            detail.textColor = .tertiaryLabel
        }
        detail.isHidden = detail.text == nil
        more.configuration?.baseForegroundColor = needsReview ? .systemOrange : .secondaryLabel
        more.isEnabled = enabled && prompt.state != .delivering
        more.isHidden = prompt.state == .delivering
        var actions: [UIMenuElement] = [
            UIAction(title: needsReview ? "Review and Send Again" : "Send Now", image: UIImage(systemName: "arrow.up")) {
                [weak self] _ in self?.onDeliver?(prompt)
            },
            UIAction(title: "Edit", image: UIImage(systemName: "pencil")) { [weak self] _ in self?.onEdit?(prompt) },
        ]
        if canMoveEarlier {
            actions.append(UIAction(title: "Move Earlier", image: UIImage(systemName: "chevron.up")) { [weak self] _ in
                self?.onMoveEarlier?(prompt)
            })
        }
        actions.append(UIMenu(options: .displayInline, children: [
            UIAction(title: "Remove", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                self?.onRemove?(prompt)
            },
        ]))
        more.menu = UIMenu(title: prompt.error ?? "", children: actions)
        text.accessibilityLabel = "Queued: \(text.text ?? "")"
        text.accessibilityValue = detail.text
    }
}

/// The task list's progress and the agents still running, in one line over the
/// conversation that opens to list them: the task line shows the list, an agent its
/// steps. A control, so it sits on glass.
final class AgentActivityStrip: AgentPanelCard {
    var onRevealTasks: (() -> Void)?
    var onShowAgent: ((AgentSubagent) -> Void)?
    var onStopAgent: ((AgentSubagent) -> Void)?
    private let header = UIButton(configuration: .plain())
    private let chevron = UIImageView()
    private let taskRow = UIButton(configuration: .plain())
    private let scroll = UIScrollView()
    private let rows = UIStackView()
    private var rowViews: [String: SubagentRow] = [:]
    private var expanded = false
    private var tasks: String?
    private var agents: [AgentSubagent] = []

    init() {
        super.init(glass: true)
        isHidden = true
        Self.style(header, symbol: "checklist")
        header.configuration?.contentInsets.trailing = 36
        header.addAction(UIAction { [weak self] _ in self?.headerTapped() }, for: .primaryActionTriggered)
        chevron.tintColor = .tertiaryLabel
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1, scale: .small)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        Self.style(taskRow, symbol: AppIcon.listTodo.symbolName)
        taskRow.accessibilityHint = "Shows the task list"
        taskRow.addAction(UIAction { [weak self] _ in self?.onRevealTasks?() }, for: .primaryActionTriggered)
        rows.axis = .vertical
        rows.translatesAutoresizingMaskIntoConstraints = false
        rows.addArrangedSubview(taskRow)
        scroll.addSubview(rows)
        scroll.isHidden = true
        let stack = UIStackView(arrangedSubviews: [header, scroll])
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        content.addSubview(chevron)
        // As tall as its rows, until a few of them; then they scroll.
        let fits = scroll.heightAnchor.constraint(equalTo: rows.heightAnchor)
        fits.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            rows.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            rows.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 6),
            rows.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -6),
            rows.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -12),
            fits,
            scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 220),
            header.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            chevron.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            chevron.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private static func style(_ button: UIButton, symbol: String) {
        button.configuration?.image = UIImage(systemName: symbol)
        button.configuration?.imagePadding = 8
        button.configuration?.baseForegroundColor = .secondaryLabel
        button.configuration?.titleLineBreakMode = .byTruncatingTail
        button.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
        button.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
        // A transformer reads the text size each time, so the title follows Dynamic Type.
        button.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .preferredFont(forTextStyle: .footnote)
            return attributes
        }
        button.contentHorizontalAlignment = .leading
        button.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (button: UIButton, _: UITraitCollection) in
            button.setNeedsUpdateConfiguration()
        }
    }

    /// Shows the task list's progress and the running agents; returns whether its size changed.
    @discardableResult
    func update(tasks: String?, agents: [AgentSubagent]) -> Bool {
        guard tasks != self.tasks || agents != self.agents else { return false }
        let wasHidden = isHidden
        let structure = agents.map(\.id) != self.agents.map(\.id) || (tasks == nil) != (self.tasks == nil)
        self.tasks = tasks
        self.agents = agents
        isHidden = tasks == nil && agents.isEmpty
        if agents.isEmpty { expanded = false }
        var parts: [String] = []
        if let tasks { parts.append(tasks) }
        if agents.count == 1, tasks == nil {
            parts.append(agents[0].description)
        } else if !agents.isEmpty {
            parts.append(agents.count == 1 ? "1 agent running" : "\(agents.count) agents running")
        }
        header.configuration?.title = parts.joined(separator: " · ")
        header.configuration?.image = UIImage(systemName: tasks == nil ? AppIcon.cpu.symbolName : "checklist")
        header.accessibilityLabel = header.configuration?.title
        taskRow.configuration?.title = tasks
        taskRow.isHidden = tasks == nil
        let ids = Set(agents.map(\.id))
        for (id, row) in rowViews where !ids.contains(id) {
            row.removeFromSuperview()
            rowViews[id] = nil
        }
        for (index, agent) in agents.enumerated() {
            let row = rowViews[agent.id] ?? makeRow()
            rowViews[agent.id] = row
            row.show(agent)
            row.menu = agentMenu(agent)
            if rows.arrangedSubviews.firstIndex(of: row) != index + 1 { rows.insertArrangedSubview(row, at: index + 1) }
        }
        applyExpansion()
        return wasHidden != isHidden || structure
    }

    private func headerTapped() {
        UISelectionFeedbackGenerator().selectionChanged()
        // With nothing to list but the tasks, the line shows them straight away.
        guard !agents.isEmpty else {
            onRevealTasks?()
            return
        }
        expanded.toggle()
        applyExpansion()
        UIView.animate(withDuration: 0.25) { self.window?.layoutIfNeeded() }
    }

    private func applyExpansion() {
        scroll.isHidden = !expanded
        chevron.isHidden = agents.isEmpty
        chevron.image = UIImage(systemName: expanded ? "chevron.down" : "chevron.up")
        header.accessibilityHint = agents.isEmpty ? "Shows the task list" : expanded ? "Hides the agents" : "Shows the agents"
        header.accessibilityValue = agents.isEmpty ? nil : expanded ? "Expanded" : "Collapsed"
    }

    private func makeRow() -> SubagentRow {
        let row = SubagentRow()
        row.addAction(UIAction { [weak self, weak row] _ in
            guard let agent = row?.agent else { return }
            self?.onShowAgent?(agent)
        }, for: .primaryActionTriggered)
        return row
    }

    private func agentMenu(_ agent: AgentSubagent) -> UIMenu {
        var actions: [UIMenuElement] = [
            UIAction(title: "Show Steps", image: AppIcon.viewList.systemImage) { [weak self] _ in self?.onShowAgent?(agent) },
        ]
        if agent.stopRequested != true {
            actions.append(UIAction(title: "Stop", image: UIImage(systemName: "stop.circle"), attributes: .destructive) {
                [weak self] _ in self?.onStopAgent?(agent)
            })
        }
        return UIMenu(title: agent.description, children: actions)
    }
}

/// One running agent: a spinner, what it was asked to do, then what it's doing now and
/// how much it has done. It grows with Dynamic Type; a long press offers Stop.
private final class SubagentRow: UIControl {
    private(set) var agent: AgentSubagent?
    var menu: UIMenu?
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let title = UILabel()
    private let activity = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        spinner.startAnimating()
        spinner.setContentHuggingPriority(.required, for: .horizontal)
        title.font = .preferredFont(forTextStyle: .subheadline)
        title.adjustsFontForContentSizeCategory = true
        title.numberOfLines = 2
        activity.font = .preferredFont(forTextStyle: .caption1)
        activity.adjustsFontForContentSizeCategory = true
        activity.textColor = .secondaryLabel
        activity.numberOfLines = 2
        let labels = UIStackView(arrangedSubviews: [title, activity])
        labels.axis = .vertical
        labels.spacing = 2
        let row = UIStackView(arrangedSubviews: [spinner, labels])
        row.spacing = 10
        row.alignment = .center
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityHint = "Shows its steps"
        focusEffect = UIFocusHaloEffect()
        isContextMenuInteractionEnabled = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var canBecomeFocused: Bool { true }

    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? .tertiarySystemFill : .clear }
    }

    func show(_ subagent: AgentSubagent) {
        agent = subagent
        title.text = subagent.description
        var parts: [String] = []
        if let uses = subagent.toolUses, uses > 0 { parts.append(uses == 1 ? "1 tool" : "\(uses) tools") }
        if let tokens = subagent.tokens, tokens > 0 { parts.append(Self.tokens(tokens)) }
        let doing = subagent.stopRequested == true ? "Stopping…"
            : subagent.activity ?? (subagent.background ? "Working in the background" : "Starting")
        activity.text = ([doing] + parts).joined(separator: " · ")
        accessibilityLabel = "\(subagent.description), \(doing)"
        accessibilityValue = parts.joined(separator: ", ")
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let menu else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in menu })
    }

    private static func tokens(_ count: Int) -> String {
        count >= 1_000_000 ? String(format: "%.1fM tokens", Double(count) / 1_000_000)
            : count >= 1_000 ? "\(count / 1_000)k tokens" : "\(count) tokens"
    }
}

/// The approval the agent waits on, pinned above the composer so it stays within reach
/// wherever the conversation is scrolled: what it wants to run, then Deny and Allow,
/// and Always Allow where the tool can be granted for the rest of the conversation.
final class AgentApprovalView: AgentPanelCard {
    var onAnswer: ((AgentChatItem, _ allow: Bool, _ always: Bool) -> Void)?
    private let title = UILabel()
    private let detail = UILabel()
    private let count = UILabel()
    private let deny = UIButton(configuration: .glass())
    private let allow = UIButton(configuration: .prominentGlass())
    private let always = UIButton(configuration: .plain())
    private var item: AgentChatItem?

    init() {
        super.init()
        isHidden = true
        let icon = UIImageView(image: AppIcon.hand.systemImage)
        icon.tintColor = .systemOrange
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .headline)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        title.font = .preferredFont(forTextStyle: .headline)
        title.adjustsFontForContentSizeCategory = true
        title.numberOfLines = 0
        count.font = .preferredFont(forTextStyle: .caption1)
        count.adjustsFontForContentSizeCategory = true
        count.textColor = .secondaryLabel
        count.setContentHuggingPriority(.required, for: .horizontal)
        detail.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
        detail.adjustsFontForContentSizeCategory = true
        detail.numberOfLines = 6
        detail.lineBreakMode = .byTruncatingMiddle
        detail.textColor = .secondaryLabel
        deny.configuration?.title = "Deny"
        allow.configuration?.title = "Allow"
        allow.tintColor = .systemOrange
        always.configuration?.baseForegroundColor = .secondaryLabel
        always.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .preferredFont(forTextStyle: .footnote)
            return attributes
        }
        deny.addAction(UIAction { [weak self] _ in self?.answer(allow: false, always: false) }, for: .primaryActionTriggered)
        allow.addAction(UIAction { [weak self] _ in self?.answer(allow: true, always: false) }, for: .primaryActionTriggered)
        always.addAction(UIAction { [weak self] _ in self?.answer(allow: true, always: true) }, for: .primaryActionTriggered)
        let header = UIStackView(arrangedSubviews: [icon, title, count])
        header.spacing = 8
        header.alignment = .firstBaseline
        let buttons = UIStackView(arrangedSubviews: [deny, allow])
        buttons.distribution = .fillEqually
        buttons.spacing = 10
        let stack = UIStackView(arrangedSubviews: [header, detail, buttons, always])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            buttons.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            always.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        accessibilityElements = [title, detail, deny, allow, always]
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows `item`, the first of `waiting` approvals; nil hides the card. Returns whether it appeared or went.
    @discardableResult
    func update(_ item: AgentChatItem?, waiting: Int, busy: Bool, alwaysTitle: String?) -> Bool {
        deny.isEnabled = !busy
        allow.isEnabled = !busy
        always.isEnabled = !busy
        always.isHidden = alwaysTitle == nil
        always.configuration?.title = alwaysTitle
        count.text = waiting > 1 ? "1 of \(waiting)" : nil
        count.isHidden = waiting < 2
        guard item != self.item else { return false }
        let appeared = (item == nil) != (self.item == nil)
        self.item = item
        isHidden = item == nil
        guard let item else { return appeared }
        let kind = item.workContext?.requestKind
        title.text = kind == "file-change" ? "Allow this edit?" : "Allow \(item.text.isEmpty ? "this" : item.text)?"
        detail.text = Self.describe(item.detail)
        detail.isHidden = detail.text?.isEmpty ?? true
        if appeared { UIAccessibility.post(notification: .screenChanged, argument: title) }
        return true
    }

    private func answer(allow: Bool, always: Bool) {
        guard let item else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onAnswer?(item, allow, always)
    }

    /// The command or path from the request's JSON input, else the JSON.
    private static func describe(_ input: String?) -> String? {
        guard let input, let data = input.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return input }
        for key in ["command", "cmd", "file_path", "path", "url", "query"] {
            if let value = object[key] as? String { return value }
        }
        return input
    }
}

/// A question too long to answer over the conversation: what the agent asks, with a
/// button that opens the form in a sheet.
final class AgentQuestionPromptView: AgentPanelCard {
    var onOpen: (() -> Void)?
    private let label = UILabel()
    private let open = UIButton(configuration: .prominentGlass())

    init() {
        super.init()
        isHidden = true
        let icon = UIImageView(image: AppIcon.circleUser.systemImage)
        icon.tintColor = .tintColor
        icon.setContentHuggingPriority(.required, for: .horizontal)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 2
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        open.configuration?.title = "Answer"
        open.setContentHuggingPriority(.required, for: .horizontal)
        open.setContentCompressionResistancePriority(.required, for: .horizontal)
        open.addAction(UIAction { [weak self] _ in self?.onOpen?() }, for: .primaryActionTriggered)
        let row = UIStackView(arrangedSubviews: [icon, label, open])
        row.spacing = 10
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            open.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows what `item` asks; nil hides the card. Returns whether it appeared or went.
    @discardableResult
    func show(_ item: AgentChatItem?) -> Bool {
        let questions = item?.questionnaire?.questions ?? []
        label.text = questions.count > 1 ? "The agent has \(questions.count) questions for you" : questions.first?.title
        let hidden = item == nil
        let changed = isHidden != hidden
        isHidden = hidden
        return changed
    }

    /// Whether `item`'s form is too long to answer over the conversation.
    static func isLong(_ item: AgentChatItem) -> Bool {
        let questions = item.questionnaire?.questions ?? []
        return questions.count > 1 || questions.contains { $0.options.count > 4 }
    }
}

/// The question an agent is waiting on, as a form: each question with its
/// choices and a field for an answer of your own, then Cancel and Submit.
/// Edits survive the snapshots that stream in while it's open.
final class AgentQuestionView: AgentPanelCard, UITextFieldDelegate {
    var onAnswer: ((AgentChatItem, [String: [String]], Bool) -> Void)?
    var onChange: ((AgentChatItem, [String: [String]]) -> Void)?
    private let scroll = UIScrollView()
    private let blocksStack = UIStackView()
    private let error = UILabel()
    private let submit = UIButton(configuration: .prominentGlass())
    private let cancel = UIButton(configuration: .glass())
    private var blocks: [QuestionBlock] = []
    private var item: AgentChatItem?
    private var fitting: NSLayoutConstraint!

    init() {
        super.init()
        isHidden = true
        blocksStack.axis = .vertical
        blocksStack.spacing = 20
        blocksStack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(blocksStack)
        scroll.keyboardDismissMode = .interactive
        error.font = .preferredFont(forTextStyle: .footnote)
        error.adjustsFontForContentSizeCategory = true
        error.textColor = .systemRed
        error.numberOfLines = 2
        error.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        submit.configuration?.title = "Submit"
        cancel.configuration?.title = "Cancel"
        for button in [submit, cancel] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.titleLabel?.numberOfLines = 1
        }
        submit.addAction(UIAction { [weak self] _ in self?.answer(cancelled: false) }, for: .primaryActionTriggered)
        cancel.addAction(UIAction { [weak self] _ in self?.answer(cancelled: true) }, for: .primaryActionTriggered)
        let footer = UIStackView(arrangedSubviews: [error, cancel, submit])
        footer.alignment = .center
        footer.spacing = 8

        let stack = UIStackView(arrangedSubviews: [scroll, footer])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        // As tall as the questions, until the pane caps it and it scrolls. Below the
        // readable column's own priority, so a tall form never narrows the column.
        fitting = scroll.heightAnchor.constraint(equalTo: blocksStack.heightAnchor)
        fitting.priority = .defaultHigh - 50
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            blocksStack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            blocksStack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            blocksStack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            blocksStack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            blocksStack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -4),
            fitting,
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows the form for `item`, keeping what's typed while it's the same
    /// question; `saved` restores answers kept from before. Returns whether
    /// the form changed.
    @discardableResult
    func update(_ item: AgentChatItem?, enabled: Bool, saved: [String: [String]]?) -> Bool {
        submit.isEnabled = enabled
        cancel.isEnabled = enabled
        blocks.forEach { $0.isEnabled = enabled }
        guard self.item?.id != item?.id || self.item?.questionnaire != item?.questionnaire else {
            self.item = item
            return false
        }
        self.item = item
        blocks.forEach { $0.removeFromSuperview() }
        blocks = []
        error.text = nil
        guard let form = item?.questionnaire else {
            isHidden = true
            return true
        }
        isHidden = false
        blocks = form.questions.map { question in
            let block = QuestionBlock(question: question)
            block.onChange = { [weak self] in self?.changed() }
            block.onChoose = { [weak self, weak block] in self?.advance(past: block) }
            block.field.delegate = self
            block.isEnabled = enabled
            if let answers = saved?[question.id] { block.restore(answers) }
            blocksStack.addArrangedSubview(block)
            return block
        }
        return true
    }

    private var answers: [String: [String]] {
        Dictionary(uniqueKeysWithValues: blocks.map { ($0.question.id, $0.answers) })
    }

    /// A single choice answers its question, so the next one scrolls into view.
    private func advance(past block: QuestionBlock?) {
        guard let block, let index = blocks.firstIndex(where: { $0 === block }), index + 1 < blocks.count else { return }
        let next = blocks[index + 1]
        layoutIfNeeded()
        scroll.scrollRectToVisible(next.convert(next.bounds, to: scroll), animated: true)
    }

    private func changed() {
        error.text = nil
        guard let item else { return }
        onChange?(item, answers)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    /// Scrolls to the first required question without an answer, focuses it,
    /// and says what's missing.
    private func revealFirstUnanswered() {
        guard let block = blocks.first(where: { $0.question.required && $0.answers.isEmpty }) else { return }
        layoutIfNeeded()
        scroll.scrollRectToVisible(block.convert(block.bounds, to: scroll), animated: true)
        if block.question.options.isEmpty { block.field.becomeFirstResponder() }
        UIAccessibility.post(notification: .layoutChanged, argument: block)
        UIAccessibility.post(notification: .announcement, argument: "Answer “\(block.question.title)” first.")
    }

    private func answer(cancelled: Bool) {
        guard let item, let form = item.questionnaire else { return }
        let answers = answers
        do {
            try form.validate(answers: answers, cancelled: cancelled)
        } catch {
            self.error.text = "Answer each required question first."
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            revealFirstUnanswered()
            return
        }
        endEditing(true)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onAnswer?(item, answers, cancelled)
    }
}

/// One question: its title, its choices with their descriptions, and a
/// field for an answer of one's own, hidden as it's typed when private.
private final class QuestionBlock: UIStackView {
    let question: AgentQuestionnaire.Question
    let field = UITextField()
    var onChange: (() -> Void)?
    /// A single-answer question was answered by a choice.
    var onChoose: (() -> Void)?
    private var choices: [UIButton] = []
    private var chosen: Set<String> = []

    var isEnabled = true {
        didSet {
            choices.forEach { $0.isEnabled = isEnabled }
            field.isEnabled = isEnabled && question.takesWrittenAnswer
        }
    }

    init(question: AgentQuestionnaire.Question) {
        self.question = question
        super.init(frame: .zero)
        axis = .vertical
        spacing = 6
        let title = UILabel()
        let text = NSMutableAttributedString(string: question.title, attributes: [
            .font: UIFont.preferredFont(forTextStyle: .headline), .foregroundColor: UIColor.label,
        ])
        if !question.required {
            text.append(NSAttributedString(string: "  Optional", attributes: [
                .font: UIFont.preferredFont(forTextStyle: .footnote), .foregroundColor: UIColor.secondaryLabel,
            ]))
        }
        title.attributedText = text
        title.numberOfLines = 0
        addArrangedSubview(title)
        setCustomSpacing(10, after: title)

        for option in question.options {
            var configuration = UIButton.Configuration.plain()
            configuration.title = option.label
            configuration.subtitle = option.description?.isEmpty == false ? option.description : nil
            configuration.titleAlignment = .leading
            configuration.imagePadding = 10
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
            configuration.baseForegroundColor = .label
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = .preferredFont(forTextStyle: .body)
                return attributes
            }
            configuration.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = .preferredFont(forTextStyle: .footnote)
                attributes.foregroundColor = .secondaryLabel
                return attributes
            }
            let button = UIButton(configuration: configuration)
            button.contentHorizontalAlignment = .leading
            button.addAction(UIAction { [weak self] _ in self?.toggle(option.label) }, for: .primaryActionTriggered)
            choices.append(button)
            addArrangedSubview(button)
        }

        field.placeholder = question.options.isEmpty ? "Your answer" : "Or write your own answer"
        field.isSecureTextEntry = question.secret
        field.borderStyle = .roundedRect
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.returnKeyType = .done
        field.accessibilityLabel = question.title
        field.addAction(UIAction { [weak self] _ in self?.typed() }, for: .editingChanged)
        if !question.options.isEmpty { setCustomSpacing(10, after: choices[choices.count - 1]) }
        // A question that takes only its options has no written answer to offer.
        if question.takesWrittenAnswer {
            addArrangedSubview(field)
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        }
        refreshChoices()
    }

    required init(coder: NSCoder) { fatalError("not used") }

    /// The chosen labels, then the typed answer; a typed answer replaces the
    /// choice of a single-answer question.
    var answers: [String] {
        let typed = field.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let picked = question.options.map(\.label).filter { chosen.contains($0) }
        if typed.isEmpty { return picked }
        return question.multiple ? picked + [typed] : [typed]
    }

    func restore(_ answers: [String]) {
        let labels = Set(question.options.map(\.label))
        chosen = Set(answers.filter { labels.contains($0) })
        field.text = question.takesWrittenAnswer ? answers.filter { !labels.contains($0) }.joined(separator: ", ") : ""
        refreshChoices()
    }

    private func toggle(_ label: String) {
        UISelectionFeedbackGenerator().selectionChanged()
        if question.multiple {
            if chosen.contains(label) { chosen.remove(label) } else { chosen.insert(label) }
        } else {
            chosen = chosen.contains(label) ? [] : [label]
            field.text = ""
        }
        refreshChoices()
        onChange?()
        if !question.multiple, !chosen.isEmpty { onChoose?() }
    }

    private func typed() {
        if !question.multiple, field.text?.isEmpty == false, !chosen.isEmpty {
            chosen = []
            refreshChoices()
        }
        onChange?()
    }

    private func refreshChoices() {
        for (button, option) in zip(choices, question.options) {
            let on = chosen.contains(option.label)
            let symbol = question.multiple
                ? (on ? AppIcon.checkbox.symbolName : AppIcon.square.symbolName)
                : (on ? "largecircle.fill.circle" : "circle")
            button.configuration?.image = UIImage(systemName: symbol)
            button.configuration?.imageColorTransformer = UIConfigurationColorTransformer { _ in
                on ? .tintColor : .tertiaryLabel
            }
            button.accessibilityTraits = on ? [.button, .selected] : .button
        }
    }
}
