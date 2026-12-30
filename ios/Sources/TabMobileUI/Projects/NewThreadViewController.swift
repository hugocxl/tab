import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// The New Thread sheet, as the desktop's New Thread popover: an optional title,
/// the task, which agent runs it, where it works and whether it reports back to
/// the coordinator.
final class NewThreadViewController: UITableViewController, UITextViewDelegate, UIAdaptivePresentationControllerDelegate {
    private let server: ServerModel
    private let project: ProjectId
    private let onStarted: (AgentChatSnapshot) -> Void
    private var draft = ProjectThreadDraft()
    private var providers: [ProjectProviderChoice] = []
    private var starting = false

    private let titleField = UITextField()
    private let taskView = UITextView()
    private let taskPlaceholder = UILabel()
    private let routeButton = UIButton(configuration: .plain())
    private let whereButton = UIButton(configuration: .plain())
    private let branchField = UITextField()
    private let reportSwitch = UISwitch()
    private lazy var startButton = UIBarButtonItem(title: "Start", style: .prominent, target: self, action: #selector(startCommand))

    private enum Row { case title, task, route, place, branch, report }

    init(server: ServerModel, project: ProjectId, onStarted: @escaping (AgentChatSnapshot) -> Void) {
        self.server = server
        self.project = project
        self.onStarted = onStarted
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The linked repositories a thread can work in, with their names.
    private var repositories: [(id: RepositoryId, name: String)] {
        (server.projects[project]?.repositories ?? []).map { ($0.repository, server.repositoryName($0.repository) ?? "Repository") }
    }

    private var sections: [[Row]] {
        var sections: [[Row]] = [[.title], [.task], [.route]]
        if !repositories.isEmpty { sections.append(draft.repository == nil ? [.place] : [.place, .branch]) }
        sections.append([.report])
        return sections
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "New Thread"
        tableView.keyboardDismissMode = .interactive
        if navigationController?.viewControllers.first === self {
            navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
                self?.close()
            })
        }
        navigationItem.rightBarButtonItem = startButton
        configureControls()
        updateControls()
        Task {
            guard let state = try? await server.readAgentProviders() else { return }
            providers = ProjectModelRules.providers(state)
            updateControls()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        navigationController?.presentationController?.delegate = self
        // Pushed from the half-height Threads list, the form needs the whole sheet.
        if let sheet = navigationController?.sheetPresentationController {
            sheet.animateChanges { sheet.selectedDetentIdentifier = .large }
        }
        if !draft.hasText { taskView.becomeFirstResponder() }
    }

    override var keyCommands: [UIKeyCommand]? {
        [UIKeyCommand(title: "Start Thread", action: #selector(startCommand), input: "\r", modifierFlags: .command)]
    }

    private func configureControls() {
        let body = UIFont.preferredFont(forTextStyle: .body)
        titleField.placeholder = "Title (optional)"
        titleField.font = body
        titleField.adjustsFontForContentSizeCategory = true
        titleField.clearButtonMode = .whileEditing
        titleField.returnKeyType = .next
        titleField.accessibilityLabel = "Title"
        titleField.addAction(UIAction { [weak self] _ in
            self?.draft.title = self?.titleField.text ?? ""
            self?.updateControls()
        }, for: .editingChanged)
        titleField.addAction(UIAction { [weak self] _ in self?.taskView.becomeFirstResponder() }, for: .editingDidEndOnExit)

        taskView.font = body
        taskView.adjustsFontForContentSizeCategory = true
        taskView.backgroundColor = .clear
        taskView.isScrollEnabled = false
        taskView.textContainerInset = .zero
        taskView.textContainer.lineFragmentPadding = 0
        taskView.delegate = self
        taskView.accessibilityLabel = "Task"
        taskPlaceholder.text = "What should the thread do?"
        taskPlaceholder.font = body
        taskPlaceholder.adjustsFontForContentSizeCategory = true
        taskPlaceholder.textColor = .placeholderText
        taskPlaceholder.numberOfLines = 0

        for button in [routeButton, whereButton] {
            button.showsMenuAsPrimaryAction = true
            button.contentHorizontalAlignment = .trailing
            button.configuration?.titleLineBreakMode = .byTruncatingTail
        }
        routeButton.accessibilityLabel = "Model"
        whereButton.accessibilityLabel = "Where"

        branchField.placeholder = "New worktree branch (optional)"
        branchField.font = .monospacedSystemFont(ofSize: body.pointSize, weight: .regular)
        branchField.adjustsFontForContentSizeCategory = true
        branchField.autocapitalizationType = .none
        branchField.autocorrectionType = .no
        branchField.spellCheckingType = .no
        branchField.smartDashesType = .no
        branchField.clearButtonMode = .whileEditing
        branchField.accessibilityLabel = "Branch"
        branchField.addAction(UIAction { [weak self] _ in
            self?.draft.branch = self?.branchField.text ?? ""
            self?.updateControls()
        }, for: .editingChanged)

        reportSwitch.addAction(UIAction { [weak self] _ in
            self?.draft.reportToCoordinator = self?.reportSwitch.isOn ?? false
        }, for: .valueChanged)
    }

    /// What the bar, the menus and the fields show for the draft now.
    private func updateControls() {
        startButton.isEnabled = draft.canStart && !starting
        if starting {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
        } else {
            navigationItem.rightBarButtonItem = startButton
        }
        isModalInPresentation = draft.hasText || starting
        tableView.isUserInteractionEnabled = !starting
        taskPlaceholder.isHidden = !taskView.text.isEmpty
        branchField.textColor = draft.branchIsValid ? .label : TabTheme.danger

        routeButton.configuration?.title = routeTitle(draft.route)
        routeButton.menu = routeMenu()
        let place = draft.repository.flatMap { id in repositories.first { $0.id == id }?.name } ?? "Project Folder"
        whereButton.configuration?.title = place
        whereButton.menu = whereMenu()
    }

    private func routeTitle(_ route: ProjectThreadDraft.Route) -> String {
        switch route {
        case .projectDefault: "Project Default"
        case .profile(let profile): "Profile: \(profile.title)"
        case .provider(let choice): choice.title
        }
    }

    private func routeMenu() -> UIMenu {
        func action(_ route: ProjectThreadDraft.Route, image: UIImage? = nil) -> UIAction {
            UIAction(title: routeTitle(route), image: image, state: draft.route == route ? .on : .off) { [weak self] _ in
                self?.draft.route = route
                self?.updateControls()
            }
        }
        var children: [UIMenuElement] = [
            action(.projectDefault),
            UIMenu(options: .displayInline, children: ProjectModelProfile.allCases.map { action(.profile($0)) }),
        ]
        if !providers.isEmpty {
            children.append(UIMenu(options: .displayInline, children: providers.map {
                action(.provider($0), image: AgentLogo.image($0.kind, side: 20))
            }))
        }
        return UIMenu(title: "Model", children: children)
    }

    private func whereMenu() -> UIMenu {
        let folder = UIAction(title: "Project Folder", image: AppIcon.layers.systemImage,
                              state: draft.repository == nil ? .on : .off) { [weak self] _ in self?.choose(nil) }
        let linked = repositories.map { repository in
            UIAction(title: repository.name, image: AppIcon.folder.systemImage,
                     state: draft.repository == repository.id ? .on : .off) { [weak self] _ in self?.choose(repository.id) }
        }
        return UIMenu(title: "Where the Thread Works", children: [folder, UIMenu(options: .displayInline, children: linked)])
    }

    private func choose(_ repository: RepositoryId?) {
        let changed = (draft.repository == nil) != (repository == nil)
        draft.repository = repository
        updateControls()
        if changed { tableView.reloadData() }
    }

    // MARK: Table

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].count }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section].first {
        case .task: "Task"
        default: nil
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch sections[section].first {
        case .place: draft.repository == nil ? "A thread in the project folder works beside the coordinator."
            : "With a branch the thread works in a new worktree on it. Without a branch the thread works in the repository as it is."
        case .report: "The coordinator hears when the thread finishes."
        default: nil
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        let margins = cell.contentView.layoutMarginsGuide
        func host(_ view: UIView, minHeight: CGFloat = 32) {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
                view.topAnchor.constraint(equalTo: margins.topAnchor),
                view.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
                view.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight),
            ])
        }
        func labeled(_ title: String, _ control: UIView) {
            let label = UILabel()
            label.text = title
            label.font = .preferredFont(forTextStyle: .body)
            label.adjustsFontForContentSizeCategory = true
            label.setContentHuggingPriority(.required, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            let row = UIStackView(arrangedSubviews: [label, control])
            row.spacing = 12
            row.alignment = .center
            host(row, minHeight: 36)
        }
        switch sections[indexPath.section][indexPath.row] {
        case .title: host(titleField)
        case .task:
            host(taskView, minHeight: UIFontMetrics(forTextStyle: .body).scaledValue(for: 120))
            taskPlaceholder.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(taskPlaceholder)
            NSLayoutConstraint.activate([
                taskPlaceholder.leadingAnchor.constraint(equalTo: taskView.leadingAnchor),
                taskPlaceholder.trailingAnchor.constraint(equalTo: taskView.trailingAnchor),
                taskPlaceholder.topAnchor.constraint(equalTo: taskView.topAnchor),
            ])
        case .route: labeled("Model", routeButton)
        case .place: labeled("Where", whereButton)
        case .branch: host(branchField)
        case .report:
            reportSwitch.isOn = draft.reportToCoordinator
            labeled("Report to Coordinator", UIView())
            cell.accessoryView = reportSwitch
            reportSwitch.accessibilityLabel = "Report to Coordinator"
        }
        return cell
    }

    func textViewDidChange(_ textView: UITextView) {
        draft.prompt = textView.text
        updateControls()
        // The task's cell grows with its text.
        UIView.performWithoutAnimation {
            tableView.beginUpdates()
            tableView.endUpdates()
        }
    }

    // MARK: Starting and closing

    @objc private func startCommand() { start() }

    private func start() {
        guard draft.canStart, !starting else { return }
        let request: ProjectThreadCreate
        do {
            request = try draft.request(project: project)
        } catch {
            showProjectMessage("Couldn't Start the Thread",
                               draft.branchIsValid ? "The title or task is too long." : "That branch name isn't valid.")
            return
        }
        starting = true
        updateControls()
        Task {
            do {
                let snapshot = try await server.createThread(request)
                starting = false
                draft = ProjectThreadDraft()
                updateControls()
                onStarted(snapshot)
            } catch {
                starting = false
                updateControls()
                showProjectError("Couldn't Start the Thread", error)
            }
        }
    }

    private func close() {
        guard draft.hasText else { return dismiss(animated: true) }
        confirmDiscard { [weak self] in self?.dismiss(animated: true) }
    }

    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        guard !starting else { return }
        confirmDiscard { [weak self] in self?.dismiss(animated: true) }
    }
}
