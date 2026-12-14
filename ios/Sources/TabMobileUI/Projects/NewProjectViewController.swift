import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// New Project, as the desktop's sheet has it: a name, an icon, what it is for
/// and, with more than one paired Mac, which one keeps it.
final class NewProjectViewController: UITableViewController, UITextViewDelegate, UIAdaptivePresentationControllerDelegate {
    private enum Section: Int, CaseIterable {
        case name, icon, goal, mac
    }

    private let app: AppModel
    private var server: ServerModel?
    private let onCreated: (ServerModel, RepositoryDescriptor) -> Void
    private let nameField = UITextField()
    private let goalView = UITextView()
    private let goalPlaceholder = UILabel()
    private var icon: AppIcon = ProjectIconCatalog.choices[0].icon
    private var iconButtons: [(icon: AppIcon, button: UIButton)] = []
    private var creating = false

    init(app: AppModel, server: ServerModel?, onCreated: @escaping (ServerModel, RepositoryDescriptor) -> Void) {
        self.app = app
        self.server = server?.isConnected == true ? server : app.servers.first { $0.isConnected } ?? server ?? app.servers.first
        self.onCreated = onCreated
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "New Project"
        tableView.keyboardDismissMode = .interactive
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.leave()
        })
        nameField.placeholder = "Project name"
        nameField.font = .preferredFont(forTextStyle: .body)
        nameField.adjustsFontForContentSizeCategory = true
        nameField.returnKeyType = .next
        nameField.clearButtonMode = .whileEditing
        nameField.accessibilityLabel = "Name"
        nameField.addAction(UIAction { [weak self] _ in self?.textChanged() }, for: .editingChanged)
        nameField.addAction(UIAction { [weak self] _ in self?.goalView.becomeFirstResponder() }, for: .editingDidEndOnExit)
        goalView.font = .preferredFont(forTextStyle: .body)
        goalView.adjustsFontForContentSizeCategory = true
        goalView.backgroundColor = .clear
        goalView.isScrollEnabled = false
        goalView.textContainerInset = .zero
        goalView.textContainer.lineFragmentPadding = 0
        goalView.delegate = self
        goalView.accessibilityLabel = "Goal"
        goalPlaceholder.text = "What do you want to work on? (optional)"
        goalPlaceholder.font = .preferredFont(forTextStyle: .body)
        goalPlaceholder.adjustsFontForContentSizeCategory = true
        goalPlaceholder.textColor = .placeholderText
        goalPlaceholder.numberOfLines = 0
        updateButtons()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        navigationController?.presentationController?.delegate = self
        nameField.becomeFirstResponder()
    }

    override var keyCommands: [UIKeyCommand]? {
        [UIKeyCommand(title: "Create", action: #selector(createCommand), input: "\r", modifierFlags: .command)]
    }

    @objc private func createCommand() { create() }

    private var name: String { (nameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    private var goal: String { goalView.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasText: Bool { !name.isEmpty || !goal.isEmpty }

    private func textChanged() {
        updateButtons()
    }

    func textViewDidChange(_ textView: UITextView) {
        goalPlaceholder.isHidden = !textView.text.isEmpty
        textChanged()
        // The cell grows with the goal.
        tableView.performBatchUpdates(nil)
    }

    private func updateButtons() {
        isModalInPresentation = hasText || creating
        if creating {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
        } else {
            let button = UIBarButtonItem(title: "Create", style: .prominent, target: self, action: #selector(createCommand))
            button.isEnabled = !name.isEmpty && server?.isConnected == true
            navigationItem.rightBarButtonItem = button
        }
        tableView.isUserInteractionEnabled = !creating
    }

    // MARK: Creating

    private func create() {
        guard !creating, let server else { return }
        guard !name.isEmpty else { return }
        guard name.count <= ProjectConfig.maxName else { return fail("Use a shorter name.") }
        guard goal.utf8.count <= ProjectConfig.maxDescription else { return fail("Shorten what you want to work on.") }
        let request = ProjectCreate(name: name, icon: icon.rawValue, description: goal,
                                    coordinatorAutoResetTokens: ProjectConfig.defaultCoordinatorAutoResetTokens,
                                    routing: .dynamicDefault)
        creating = true
        updateButtons()
        Task { [weak self] in
            do {
                let descriptor = try await server.createProject(request)
                guard let self else { return }
                let onCreated = onCreated
                dismiss(animated: true) { onCreated(server, descriptor) }
            } catch {
                guard let self else { return }
                creating = false
                updateButtons()
                showProjectError("Couldn't Create the Project", error)
            }
        }
    }

    private func fail(_ message: String) {
        showProjectMessage("Couldn't Create the Project", message)
    }

    private func leave() {
        guard !creating else { return }
        guard hasText else { return dismiss(animated: true) }
        confirmDiscard { [weak self] in self?.dismiss(animated: true) }
    }

    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        leave()
    }

    // MARK: Table

    private var sections: [Section] { app.servers.count > 1 ? Section.allCases : [.name, .icon, .goal] }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 1 }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section] {
        case .name: "Name"
        case .icon: "Icon"
        case .goal: "Goal"
        case .mac: "Mac"
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch sections[section] {
        case .goal: "The coordinator starts from it, and every agent in the project shares it."
        default: nil
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        switch sections[indexPath.section] {
        case .name: host(nameField, in: cell)
        case .icon: host(iconGrid(), in: cell)
        case .goal:
            host(goalView, in: cell, minimumHeight: 88)
            goalPlaceholder.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(goalPlaceholder)
            NSLayoutConstraint.activate([
                goalPlaceholder.topAnchor.constraint(equalTo: goalView.topAnchor),
                goalPlaceholder.leadingAnchor.constraint(equalTo: goalView.leadingAnchor),
                goalPlaceholder.trailingAnchor.constraint(equalTo: goalView.trailingAnchor),
            ])
            goalPlaceholder.isHidden = !goalView.text.isEmpty
        case .mac:
            var content = cell.defaultContentConfiguration()
            content.text = server?.server.name ?? "Choose a Mac"
            content.secondaryText = server.map { $0.isConnected ? nil : "Not connected" } ?? nil
            content.image = UIImage(systemName: "laptopcomputer")
            cell.contentConfiguration = content
            let button = UIButton(configuration: .plain())
            button.configuration?.image = UIImage(systemName: "chevron.up.chevron.down")
            button.accessibilityLabel = "Choose a Mac"
            button.showsMenuAsPrimaryAction = true
            button.menu = macMenu()
            button.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
            cell.accessoryView = button
        }
        return cell
    }

    private func macMenu() -> UIMenu {
        UIMenu(title: "Mac", children: app.servers.map { model in
            UIAction(title: model.server.name, subtitle: model.isConnected ? nil : "Not connected",
                     image: UIImage(systemName: "laptopcomputer"),
                     attributes: model.isConnected ? [] : .disabled,
                     state: model === server ? .on : .off) { [weak self] _ in
                guard let self else { return }
                server = model
                updateButtons()
                if let index = sections.firstIndex(of: .mac) {
                    tableView.reloadSections(IndexSet(integer: index), with: .none)
                }
            }
        })
    }

    /// Every icon a project can have, wrapping onto as many lines as the width needs.
    private func iconGrid() -> UIView {
        iconButtons = ProjectIconCatalog.choices.map { choice in
            var configuration = UIButton.Configuration.plain()
            configuration.image = choice.icon.systemImage
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .title3)
            let button = UIButton(configuration: configuration)
            button.accessibilityLabel = choice.label
            button.layer.cornerRadius = 10
            button.layer.cornerCurve = .continuous
            button.addAction(UIAction { [weak self] _ in self?.select(choice.icon) }, for: .primaryActionTriggered)
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 44),
                button.heightAnchor.constraint(equalToConstant: 44),
            ])
            return (choice.icon, button)
        }
        let rows = stride(from: 0, to: iconButtons.count, by: 6).map { start in
            let row = UIStackView(arrangedSubviews: iconButtons[start..<min(start + 6, iconButtons.count)].map(\.button))
            row.spacing = 4
            row.distribution = .equalSpacing
            return row
        }
        let grid = UIStackView(arrangedSubviews: rows)
        grid.axis = .vertical
        grid.spacing = 4
        select(icon)
        return grid
    }

    private func select(_ icon: AppIcon) {
        self.icon = icon
        for entry in iconButtons {
            let selected = entry.icon == icon
            entry.button.backgroundColor = selected ? UIColor.tintColor.withAlphaComponent(0.18) : .clear
            entry.button.tintColor = selected ? .tintColor : .secondaryLabel
            entry.button.accessibilityTraits = selected ? [.button, .selected] : .button
        }
    }

    private func host(_ view: UIView, in cell: UITableViewCell, minimumHeight: CGFloat = 44) {
        view.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(view)
        let margins = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: margins.topAnchor),
            view.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumHeight - 16),
        ])
    }
}
