import SafariServices
import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// The repository's open pull requests, read through the Mac's `gh`: each
/// opens in Safari or merges, and a new one opens with a title and
/// description the coding agent can draft.
final class PullRequestsViewController: UITableViewController {
    private let controller: SourceControlController

    init(controller: SourceControlController) {
        self.controller = controller
        super.init(style: .insetGrouped)
        title = "Pull Requests"
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        let create = UIBarButtonItem(title: "New Pull Request", image: AppIcon.plus.systemImage, primaryAction: UIAction { [weak self] _ in self?.showCreate() })
        create.accessibilityLabel = "New Pull Request"
        navigationItem.rightBarButtonItem = create
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        refreshControl = UIRefreshControl(frame: .zero, primaryAction: UIAction { [weak self] _ in self?.reload() })
        reload()
    }

    private func reload() {
        Task { [weak self] in
            guard let self else { return }
            await controller.loadPullRequests()
            refreshControl?.endRefreshing()
        }
    }

    override func updateProperties() {
        super.updateProperties()
        let list = controller.pullRequests
        let failure = controller.pullRequestsFailure
        if let failure, list == nil {
            var failed = UIContentUnavailableConfiguration.empty()
            failed.image = AppIcon.triangleAlert.systemImage
            failed.text = "Couldn't Read Pull Requests"
            failed.secondaryText = failure
            var retry = UIButton.Configuration.borderedProminent()
            retry.title = "Try Again"
            failed.button = retry
            failed.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.reload() }
            contentUnavailableConfiguration = failed
        } else if list == nil {
            var loading = UIContentUnavailableConfiguration.loading()
            loading.text = "Loading Pull Requests"
            contentUnavailableConfiguration = loading
        } else if list?.isEmpty == true {
            var empty = UIContentUnavailableConfiguration.empty()
            empty.image = AppIcon.github.systemImage
            empty.text = "No Open Pull Requests"
            empty.secondaryText = "Open one for this branch with the add button."
            contentUnavailableConfiguration = empty
        } else {
            contentUnavailableConfiguration = nil
        }
        tableView.reloadData()
    }

    private var pullRequests: [GitPullRequest] { controller.pullRequests ?? [] }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { pullRequests.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        let pullRequest = pullRequests[indexPath.row]
        var content = UIListContentConfiguration.subtitleCell()
        content.text = "#\(pullRequest.number) \(pullRequest.title)"
        content.secondaryText = Self.detail(pullRequest)
        content.secondaryTextProperties.color = .secondaryLabel
        content.image = AppIcon.github.systemImage
        content.imageProperties.tintColor = pullRequest.draft ? .secondaryLabel : TabTheme.success
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    static func detail(_ pullRequest: GitPullRequest) -> String {
        var parts = ["\(pullRequest.headBranch) → \(pullRequest.baseBranch)"]
        if pullRequest.draft { parts.append("Draft") }
        let checks = pullRequest.checks
        if checks.failing > 0 {
            parts.append("\(checks.failing) failing")
        } else if checks.pending > 0 {
            parts.append("\(checks.pending) pending")
        } else if checks.passing > 0 {
            parts.append("Checks passed")
        }
        if !pullRequest.author.isEmpty { parts.append(pullRequest.author) }
        return parts.joined(separator: " · ")
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let pullRequest = pullRequests[indexPath.row]
        let sheet = UIAlertController(title: "#\(pullRequest.number) \(pullRequest.title)", message: Self.detail(pullRequest),
                                      preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Open in Safari", style: .default) { [weak self] _ in self?.open(pullRequest) })
        sheet.addAction(UIAlertAction(title: "Copy Link", style: .default) { _ in UIPasteboard.general.string = pullRequest.url })
        if !pullRequest.draft, pullRequest.mergeable != false {
            sheet.addAction(UIAlertAction(title: "Merge…", style: .default) { [weak self] _ in
                self?.chooseMerge(pullRequest, from: indexPath)
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in tableView.deselectRow(at: indexPath, animated: true) })
        sheet.popoverPresentationController?.sourceView = tableView.cellForRow(at: indexPath)
        present(sheet, animated: true) { tableView.deselectRow(at: indexPath, animated: true) }
    }

    private func open(_ pullRequest: GitPullRequest) {
        guard let url = URL(string: pullRequest.url), url.scheme == "https" else { return }
        present(SFSafariViewController(url: url), animated: true)
    }

    private func chooseMerge(_ pullRequest: GitPullRequest, from indexPath: IndexPath) {
        let sheet = UIAlertController(title: "Merge #\(pullRequest.number)?",
                                      message: "Merges into \(pullRequest.baseBranch) on GitHub and deletes \(pullRequest.headBranch).",
                                      preferredStyle: .actionSheet)
        let methods: [(GitMergeMethod, String)] = [(.squash, "Squash and Merge"), (.merge, "Create a Merge Commit"), (.rebase, "Rebase and Merge")]
        for (method, title) in methods {
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in self?.merge(pullRequest, method: method) })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.popoverPresentationController?.sourceView = tableView.cellForRow(at: indexPath)
        present(sheet, animated: true)
    }

    private func merge(_ pullRequest: GitPullRequest, method: GitMergeMethod) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await controller.merge(pullRequest, method: method, deleteBranch: true)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                showError("Couldn't Merge", error.localizedDescription)
            }
        }
    }

    private func showCreate() {
        let composer = PullRequestComposerViewController(controller: controller) { [weak self] created in
            guard let created else { return }
            self?.open(created)
        }
        present(composer.inSheet(), animated: true)
    }

    private func showError(_ title: String, _ message: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

/// A new pull request's title and description, drafted by the agent or
/// typed; Create pushes the branch and opens it on GitHub.
final class PullRequestComposerViewController: UITableViewController, UITextViewDelegate, UIAdaptivePresentationControllerDelegate {
    private let controller: SourceControlController
    private let onCreated: (GitPullRequest?) -> Void
    private let titleField = UITextField()
    private let body = UITextView()
    private let draftSwitch = UISwitch()
    private var working = false

    init(controller: SourceControlController, onCreated: @escaping (GitPullRequest?) -> Void) {
        self.controller = controller
        self.onCreated = onCreated
        super.init(style: .insetGrouped)
        title = "New Pull Request"
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func inSheet() -> UINavigationController {
        let navigation = UINavigationController(rootViewController: self)
        navigation.modalPresentationStyle = .formSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        navigation.presentationController?.delegate = self
        return navigation
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.attemptDismiss()
        })
        let create = UIBarButtonItem(title: "Create", primaryAction: UIAction { [weak self] _ in self?.create() })
        create.style = .prominent
        navigationItem.rightBarButtonItem = create
        titleField.placeholder = "Title"
        titleField.font = .preferredFont(forTextStyle: .body)
        titleField.adjustsFontForContentSizeCategory = true
        titleField.accessibilityLabel = "Title"
        titleField.addAction(UIAction { [weak self] _ in self?.refresh() }, for: .editingChanged)
        body.font = .preferredFont(forTextStyle: .body)
        body.adjustsFontForContentSizeCategory = true
        body.backgroundColor = .clear
        body.delegate = self
        body.accessibilityLabel = "Description"
        draftSwitch.accessibilityLabel = "Open as Draft"
        tableView.keyboardDismissMode = .interactive
        refresh()
    }

    private var hasText: Bool { !(titleField.text ?? "").isEmpty || !body.text.isEmpty }

    private func refresh() {
        navigationItem.rightBarButtonItem?.isEnabled = !working
            && !(titleField.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        isModalInPresentation = hasText || working
    }

    func textViewDidChange(_ textView: UITextView) { refresh() }

    override func numberOfSections(in tableView: UITableView) -> Int { 3 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { section == 2 ? 2 : 1 }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: "Title"
        case 1: "Description"
        default: nil
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 2 ? "Create pushes the branch and opens the pull request against the repository's default branch." : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell()
        cell.selectionStyle = .none
        switch (indexPath.section, indexPath.row) {
        case (0, _):
            embed(titleField, in: cell, minHeight: 44)
        case (1, _):
            embed(body, in: cell, minHeight: 180)
        case (2, 0):
            var content = UIListContentConfiguration.cell()
            content.text = working ? "Drafting…" : "Draft with Agent"
            content.image = AppIcon.sparkles.systemImage
            content.textProperties.color = working ? .secondaryLabel : .tintColor
            cell.contentConfiguration = content
            cell.selectionStyle = .default
            cell.accessibilityTraits = working ? [.button, .notEnabled] : .button
        default:
            var content = UIListContentConfiguration.cell()
            content.text = "Open as Draft"
            cell.contentConfiguration = content
            cell.accessoryView = draftSwitch
        }
        return cell
    }

    private func embed(_ view: UIView, in cell: UITableViewCell, minHeight: CGFloat) {
        view.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.trailingAnchor),
            view.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 4),
            view.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -4),
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight),
        ])
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath == IndexPath(row: 0, section: 2), !working else { return }
        setWorking(true)
        Task { [weak self] in
            guard let self else { return }
            do {
                let draft = try await controller.draftPullRequest()
                titleField.text = draft.title
                body.text = draft.body
                UIAccessibility.post(notification: .announcement, argument: "Pull request drafted")
            } catch {
                showError("Couldn't Draft the Pull Request", error.localizedDescription)
            }
            setWorking(false)
        }
    }

    private func setWorking(_ working: Bool) {
        self.working = working
        tableView.reloadRows(at: [IndexPath(row: 0, section: 2)], with: .none)
        refresh()
    }

    private func create() {
        let title = (titleField.text ?? "").trimmingCharacters(in: .whitespaces)
        let description = body.text ?? ""
        let draft = draftSwitch.isOn
        setWorking(true)
        Task { [weak self] in
            guard let self else { return }
            do {
                let created = try await controller.createPullRequest(title: title, body: description, draft: draft)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                let onCreated = onCreated
                dismiss(animated: true) { onCreated(created) }
            } catch {
                setWorking(false)
                showError("Couldn't Create the Pull Request", error.localizedDescription)
            }
        }
    }

    private func showError(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func attemptDismiss() {
        guard hasText else {
            dismiss(animated: true)
            return
        }
        let alert = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Discard Pull Request", style: .destructive) { [weak self] _ in self?.dismiss(animated: true) })
        alert.addAction(UIAlertAction(title: "Keep Editing", style: .cancel))
        alert.popoverPresentationController?.barButtonItem = navigationItem.leftBarButtonItem
        present(alert, animated: true)
    }

    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        guard !working else { return }
        attemptDismiss()
    }
}
