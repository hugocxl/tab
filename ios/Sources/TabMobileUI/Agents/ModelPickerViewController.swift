import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// The composer's model picker, in a sheet: the Mac's agents, each account
/// with its accent color and how it's signed in, then the chosen agent's
/// models, the reasoning effort on a slider and plan mode. Once the
/// conversation has started it stays with its agent.
final class ModelPickerViewController: UITableViewController {
    private let controller: AgentChatController
    private let effortCell = EffortCell()
    private let planSwitch = UISwitch()
    private var content = Content()

    /// What the agents and models sections show.
    private struct Content: Equatable {
        var agents: [AgentRow] = []
        var models: [ModelRow] = []
        var agentsFooter: String?
        var modelsFooter: String?
        var showsEffort = false
    }

    /// One of the Mac's agents, such as a Claude account.
    private struct AgentRow: Equatable {
        var provider: AgentProviderConfig
        /// How it's signed in, or why it can't run.
        var detail: String?
        var unavailable = false
        var enabled = true
        var checked = false
    }

    /// A model of the chosen agent, or a note while they load or are missing.
    private struct ModelRow: Equatable {
        var id: String?
        var title: String
        var enabled = true
        var checked = false
    }

    private enum Section: Int, CaseIterable { case agents, models, options }

    init(controller: AgentChatController) {
        self.controller = controller
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The picker in a navigation controller, as a sheet that starts at half
    /// the screen.
    func inSheet() -> UINavigationController {
        let navigation = UINavigationController(rootViewController: self)
        navigation.modalPresentationStyle = .pageSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
        return navigation
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Agent and Model"
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "agent")
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "model")
        effortCell.slider.addAction(UIAction { [weak self] _ in self?.effortChanged() }, for: .valueChanged)
        planSwitch.addAction(UIAction { [weak self] _ in self?.controller.togglePlanMode() }, for: .valueChanged)
        // Sign-ins and accounts may have changed on the Mac since the pane opened.
        controller.refreshProviders()
    }

    // MARK: Updates

    private func currentContent() -> Content {
        let selected = controller.selection.providerKey
        var next = Content()
        next.agents = controller.providers.map { provider in
            let unavailable = controller.unavailability(provider)
            // An account's own name leaves its kind unsaid; say it when nothing else does.
            let kind = provider.title == provider.kind.name ? nil : provider.kind.name
            return AgentRow(provider: provider, detail: unavailable?.badge ?? controller.account(provider) ?? kind,
                            unavailable: unavailable != nil, enabled: controller.canSelect(provider),
                            checked: provider.id == selected)
        }
        if next.agents.isEmpty {
            next.agentsFooter = "Add an agent in Settings › Agents on your Mac to choose a model."
        } else if !controller.canChangeProvider, next.agents.contains(where: { !$0.enabled }) {
            next.agentsFooter = "This conversation stays with \(controller.selectedProvider.title). Open a new agent pane to use another agent."
        }

        let provider = controller.selectedProvider
        let unavailable = controller.unavailability(provider)
        let current = controller.effectiveModel
        if let models = controller.models[provider.id], !models.isEmpty {
            next.models = models.map { ModelRow(id: $0.id, title: $0.title, checked: $0.id == current) }
            // The conversation's model stays listed when the agent no longer reports it.
            if let current, !models.contains(where: { $0.id == current }) {
                next.models.append(ModelRow(id: nil, title: current, enabled: false, checked: true))
            }
        } else if !next.agents.isEmpty {
            let note = !provider.enabled ? "Turned off" : unavailable != nil ? "Models unavailable"
                : controller.models[provider.id] == nil ? "Loading models…" : "No models reported"
            next.models = [ModelRow(id: nil, title: note, enabled: false)]
        }
        next.modelsFooter = unavailable?.detail
        next.showsEffort = !(controller.selectedModel?.reasoningEfforts ?? []).isEmpty
        return next
    }

    override func updateProperties() {
        super.updateProperties()
        let next = currentContent()
        let previous = content
        content = next

        let model = controller.selectedModel
        effortCell.show(efforts: model?.reasoningEfforts ?? [], chosen: controller.effort, default: model?.defaultReasoningEffort)
        let free = controller.status == .idle || controller.status == .failed
        planSwitch.isEnabled = free
        if planSwitch.isOn != controller.planMode { planSwitch.setOn(controller.planMode, animated: viewIfLoaded?.window != nil) }

        guard isViewLoaded else { return }
        if next.showsEffort != previous.showsEffort || next.agents.isEmpty != previous.agents.isEmpty {
            tableView.reloadData()
            return
        }
        // Only the agents and models reload: the slider keeps tracking a finger mid-drag.
        if next != previous {
            UIView.performWithoutAnimation {
                tableView.reloadSections([Section.agents.rawValue, Section.models.rawValue], with: .none)
            }
        }
        if let plan = tableView.cellForRow(at: IndexPath(row: next.showsEffort ? 1 : 0, section: Section.options.rawValue)) {
            configurePlan(plan, free: free)
        }
    }

    private func effortChanged() {
        controller.select(effort: effortCell.effort)
    }

    // MARK: Table

    override func numberOfSections(in tableView: UITableView) -> Int { Section.allCases.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Section(rawValue: section) {
        case .agents: max(content.agents.count, 1)
        case .models: content.models.count
        case .options: content.showsEffort ? 2 : 1
        case nil: 0
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch Section(rawValue: section) {
        case .agents: "Agent"
        case .models: content.models.isEmpty ? nil : "Model"
        default: nil
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch Section(rawValue: section) {
        case .agents: content.agentsFooter
        case .models: content.modelsFooter
        default: nil
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch Section(rawValue: indexPath.section) {
        case .agents: return agentCell(at: indexPath)
        case .models: return modelCell(at: indexPath)
        default: break
        }
        if content.showsEffort && indexPath.row == 0 { return effortCell }
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        cell.accessoryView = planSwitch
        configurePlan(cell, free: planSwitch.isEnabled)
        return cell
    }

    private static let logoSide: CGFloat = 28

    private func agentCell(at indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "agent", for: indexPath)
        guard content.agents.indices.contains(indexPath.row) else {
            var note = UIListContentConfiguration.cell()
            note.text = "No agents added"
            note.textProperties.color = .secondaryLabel
            cell.contentConfiguration = note
            cell.contentView.alpha = 1
            cell.accessoryType = .none
            cell.selectionStyle = .none
            cell.accessibilityTraits = .staticText
            return cell
        }
        let row = content.agents[indexPath.row]
        var configuration = UIListContentConfiguration.subtitleCell()
        // The account's accent color rides on the logo, as in the Mac's model menu.
        configuration.image = AgentLogo.image(row.provider, side: Self.logoSide)
        configuration.imageProperties.maximumSize = CGSize(width: Self.logoSide, height: Self.logoSide)
        configuration.imageProperties.reservedLayoutSize = CGSize(width: Self.logoSide, height: Self.logoSide)
        configuration.imageProperties.tintColor = nil
        configuration.text = row.provider.title
        configuration.secondaryText = row.detail
        configuration.secondaryTextProperties.color = row.unavailable ? .systemOrange : .secondaryLabel
        cell.contentConfiguration = configuration
        cell.contentView.alpha = row.enabled ? 1 : 0.4
        cell.accessoryType = row.checked ? .checkmark : .none
        cell.selectionStyle = row.enabled ? .default : .none
        cell.accessibilityTraits = row.enabled ? .button : [.button, .notEnabled]
        return cell
    }

    private func modelCell(at indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "model", for: indexPath)
        let row = content.models[indexPath.row]
        var configuration = UIListContentConfiguration.cell()
        configuration.text = row.title
        configuration.textProperties.color = row.enabled || row.checked ? .label : .secondaryLabel
        cell.contentConfiguration = configuration
        cell.accessoryType = row.checked ? .checkmark : .none
        cell.selectionStyle = row.enabled ? .default : .none
        cell.accessibilityTraits = row.enabled ? .button : .staticText
        return cell
    }

    private func configurePlan(_ cell: UITableViewCell, free: Bool) {
        var content = UIListContentConfiguration.subtitleCell()
        content.text = "Plan Mode"
        content.secondaryText = free ? "Plans before changing anything" : "Changes after the current response"
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
    }

    override func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        switch Section(rawValue: indexPath.section) {
        case .agents: content.agents.indices.contains(indexPath.row) && content.agents[indexPath.row].enabled
        case .models: content.models[indexPath.row].enabled
        default: false
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch Section(rawValue: indexPath.section) {
        case .agents:
            guard content.agents.indices.contains(indexPath.row) else { return }
            let row = content.agents[indexPath.row]
            guard row.enabled, !row.checked else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            // Another agent starts on its own default model.
            controller.select(provider: row.provider, model: nil)
        case .models:
            let row = content.models[indexPath.row]
            guard row.enabled, let model = row.id else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            controller.select(provider: controller.selectedProvider, model: model)
        default: break
        }
    }
}

/// "Effort" and the chosen level above a slider with a stop per level, Auto
/// first.
private final class EffortCell: UITableViewCell {
    let slider = EffortSlider()
    private let valueLabel = UILabel()
    private var efforts: [AgentReasoningEffort] = []
    private var defaultEffort: AgentReasoningEffort?

    /// The chosen level; nil is Auto, the model's default.
    var effort: AgentReasoningEffort? {
        slider.value == 0 ? nil : efforts[slider.value - 1]
    }

    init() {
        super.init(style: .default, reuseIdentifier: nil)
        selectionStyle = .none
        let title = UILabel()
        title.text = "Effort"
        title.font = .preferredFont(forTextStyle: .body)
        title.adjustsFontForContentSizeCategory = true
        valueLabel.font = .preferredFont(forTextStyle: .body)
        valueLabel.adjustsFontForContentSizeCategory = true
        valueLabel.textColor = .secondaryLabel
        valueLabel.textAlignment = .right
        let top = UIStackView(arrangedSubviews: [title, valueLabel])
        top.spacing = 8
        let stack = UIStackView(arrangedSubviews: [top, slider])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            slider.heightAnchor.constraint(equalToConstant: EffortSlider.height),
        ])
        slider.addAction(UIAction { [weak self] _ in self?.refreshValue() }, for: .valueChanged)
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(efforts: [AgentReasoningEffort], chosen: AgentReasoningEffort?, default: AgentReasoningEffort?) {
        self.efforts = efforts
        defaultEffort = `default`
        slider.labels = ["Auto"] + efforts.map(\.title)
        if !slider.isTracking {
            slider.value = chosen.flatMap { efforts.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        }
        refreshValue()
    }

    private func refreshValue() {
        // Auto names the level it stands for.
        valueLabel.text = effort?.title ?? defaultEffort.map { "Auto · \($0.title)" } ?? "Auto"
    }
}

/// A slider that stops at each of its labels: a capsule track whose filled
/// part runs from warm to cool as the level rises, a dot per stop and a
/// white thumb.
private final class EffortSlider: UIControl {
    static let height: CGFloat = 32
    private static let thumbInset: CGFloat = 2

    var labels: [String] = [] {
        didSet {
            guard labels != oldValue else { return }
            value = min(value, max(labels.count - 1, 0))
            setNeedsLayout()
        }
    }
    var value = 0 {
        didSet {
            guard value != oldValue else { return }
            setNeedsLayout()
            accessibilityValue = labels.indices.contains(value) ? labels[value] : nil
        }
    }

    private let track = UIView()
    /// Clips the gradient to the filled part, so the fill follows the thumb
    /// in the same animation.
    private let fill = UIView()
    private let gradient = GradientView()
    private var dots: [CALayer] = []
    private let thumb = UIView()
    private var dragging = false

    override var isTracking: Bool { dragging }

    override init(frame: CGRect) {
        super.init(frame: frame)
        track.backgroundColor = .tertiarySystemFill
        track.isUserInteractionEnabled = false
        track.layer.cornerCurve = .continuous
        addSubview(track)
        fill.clipsToBounds = true
        fill.layer.cornerCurve = .continuous
        fill.addSubview(gradient)
        track.addSubview(fill)
        thumb.backgroundColor = .white
        thumb.isUserInteractionEnabled = false
        thumb.layer.shadowColor = UIColor.black.cgColor
        thumb.layer.shadowOpacity = 0.2
        thumb.layer.shadowRadius = 3
        thumb.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(thumb)
        isAccessibilityElement = true
        accessibilityLabel = "Effort"
        accessibilityTraits = .adjustable
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragged)))
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in self.setNeedsLayout() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var thumbSide: CGFloat { bounds.height - 2 * Self.thumbInset }

    /// The thumb's center at each stop, from the first to the last.
    private func center(of stop: Int) -> CGFloat {
        let first = Self.thumbInset + thumbSide / 2
        let last = bounds.width - first
        guard labels.count > 1 else { return first }
        return first + (last - first) * CGFloat(stop) / CGFloat(labels.count - 1)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.frame = bounds
        track.layer.cornerRadius = bounds.height / 2
        gradient.frame = track.bounds
        gradient.colors = [UIColor(white: 0.95, alpha: 1), .systemYellow, .systemGreen, .systemBlue, .systemPurple, .systemPink]
            .map { $0.resolvedColor(with: traitCollection).cgColor }
        let thumbCenter = center(of: value)

        while dots.count < labels.count {
            let dot = CALayer()
            track.layer.addSublayer(dot)
            dots.append(dot)
        }
        while dots.count > labels.count { dots.removeLast().removeFromSuperlayer() }
        for (stop, dot) in dots.enumerated() {
            let side: CGFloat = 4
            dot.frame = CGRect(x: center(of: stop) - side / 2, y: (bounds.height - side) / 2, width: side, height: side)
            dot.cornerRadius = side / 2
            let color: UIColor = stop <= value ? .black.withAlphaComponent(0.25) : .tertiaryLabel
            dot.backgroundColor = color.resolvedColor(with: traitCollection).cgColor
        }
        CATransaction.commit()
        fill.frame = CGRect(x: 0, y: 0, width: thumbCenter + thumbSide / 2 + Self.thumbInset, height: bounds.height)
        fill.layer.cornerRadius = bounds.height / 2
        thumb.bounds = CGRect(x: 0, y: 0, width: thumbSide, height: thumbSide)
        thumb.layer.cornerRadius = thumbSide / 2
        thumb.center = CGPoint(x: thumbCenter, y: bounds.midY)
    }

    /// The stop nearest `x`.
    private func stop(at x: CGFloat) -> Int {
        guard labels.count > 1 else { return 0 }
        let first = center(of: 0)
        let step = (center(of: labels.count - 1) - first) / CGFloat(labels.count - 1)
        return min(max(Int(((x - first) / step).rounded()), 0), labels.count - 1)
    }

    private func move(to stop: Int, animated: Bool) {
        guard stop != value else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        value = stop
        if animated {
            UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0) {
                self.layoutIfNeeded()
            }
        } else {
            layoutIfNeeded()
        }
        sendActions(for: .valueChanged)
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            dragging = true
            move(to: stop(at: gesture.location(in: self).x), animated: true)
        default:
            dragging = false
        }
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        move(to: stop(at: gesture.location(in: self).x), animated: true)
    }

    override func accessibilityIncrement() { move(to: min(value + 1, labels.count - 1), animated: true) }
    override func accessibilityDecrement() { move(to: max(value - 1, 0), animated: true) }
}

/// A left-to-right gradient as a view's own layer.
private final class GradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    var colors: [CGColor] {
        get { (layer as? CAGradientLayer)?.colors as? [CGColor] ?? [] }
        set { (layer as? CAGradientLayer)?.colors = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        (layer as? CAGradientLayer)?.startPoint = CGPoint(x: 0, y: 0.5)
        (layer as? CAGradientLayer)?.endPoint = CGPoint(x: 1, y: 0.5)
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}
