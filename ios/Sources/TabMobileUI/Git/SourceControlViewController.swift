import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A repository's Source Control, as the Mac's right sidebar panel: the
/// branch and how far it is from its upstream, the changed files grouped
/// Staged, Changes and Untracked, each opening its diff, and Commit and Push.
/// Swipe a file to stage, unstage or discard it. It follows the Mac's
/// `gitChanged` reports without polling.
final class SourceControlViewController: UITableViewController {
    let controller: SourceControlController
    private let commitItem = UIBarButtonItem()
    private let pushItem = UIBarButtonItem()
    /// What the table shows, so a status that didn't change keeps the rows (and any open swipe).
    private var shown: (SourceControlChanges, GitSummary?)?

    private enum Section {
        case branch
        case empty
        case group(SourceControlChanges.Section)
    }

    private var sections: [Section] = []

    init(server: ServerModel, repository: RepositoryId) {
        controller = SourceControlController(server: server, repository: repository)
        super.init(style: .insetGrouped)
        title = "Source Control"
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// This screen in a navigation controller, as a resizable sheet.
    func inSheet() -> UINavigationController {
        let navigation = UINavigationController(rootViewController: self)
        navigation.modalPresentationStyle = .pageSheet
        navigation.isToolbarHidden = false
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.selectedDetentIdentifier = .large
            sheet.prefersGrabberVisible = true
        }
        return navigation
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.subtitle = controller.server.repository(controller.repository)?.name
        if navigationController?.viewControllers.first === self {
            navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
                self?.dismiss(animated: true)
            })
        }
        let more = UIBarButtonItem(image: AppIcon.ellipsis.systemImage, menu: UIMenu(children: [
            UIAction(title: "Refresh", image: AppIcon.refresh.systemImage) { [weak self] _ in self?.controller.refresh() },
            UIAction(title: "Pull", image: AppIcon.circleArrowDown.systemImage) { [weak self] _ in self?.pull() },
            UIAction(title: "History", image: AppIcon.history.systemImage) { [weak self] _ in self?.showHistory() },
            UIAction(title: "Pull Requests", image: AppIcon.github.systemImage) { [weak self] _ in self?.showPullRequests() },
        ]))
        more.accessibilityLabel = "More"
        navigationItem.rightBarButtonItem = more

        commitItem.primaryAction = UIAction(title: "Commit") { [weak self] _ in self?.showCommit() }
        commitItem.style = .prominent
        pushItem.primaryAction = UIAction(title: "Push", image: AppIcon.circleArrowUp.systemImage) { [weak self] _ in self?.push() }
        toolbarItems = [pushItem, .flexibleSpace(), commitItem]

        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        refreshControl = UIRefreshControl(frame: .zero, primaryAction: UIAction { [weak self] _ in
            self?.controller.refresh()
            self?.refreshControl?.endRefreshing()
        })
        controller.start()
    }

    override func updateProperties() {
        super.updateProperties()
        let phase = controller.phase
        let changes = controller.changes
        let summary = controller.summary
        let busy = controller.busy
        switch phase {
        case .loading:
            var loading = UIContentUnavailableConfiguration.loading()
            loading.text = "Loading Changes"
            contentUnavailableConfiguration = loading
        case .failed(let message):
            var failed = UIContentUnavailableConfiguration.empty()
            failed.image = AppIcon.triangleAlert.systemImage
            failed.text = "Couldn't Read the Repository"
            failed.secondaryText = message
            var retry = UIButton.Configuration.borderedProminent()
            retry.title = "Try Again"
            failed.button = retry
            failed.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.controller.refresh() }
            contentUnavailableConfiguration = failed
        case .loaded:
            contentUnavailableConfiguration = nil
        }
        commitItem.isEnabled = !busy && phase == .loaded && (!changes.isEmpty || summary?.head != nil)
        pushItem.isEnabled = !busy && phase == .loaded
        let ahead = summary?.ahead ?? 0
        pushItem.title = ahead > 0 ? "Push \(ahead)" : "Push"
        pushItem.accessibilityLabel = ahead > 0 ? "Push \(ahead) commits" : "Push"
        if shown.map({ $0.0 != changes || $0.1 != summary }) ?? true {
            shown = (changes, summary)
            sections = [.branch] + (changes.isEmpty ? [.empty] : changes.sections.map { .group($0) })
            tableView.reloadData()
        }
    }

    // MARK: Actions

    private func run(_ work: @escaping () async -> String?, success: (() -> Void)? = nil) {
        Task { [weak self] in
            guard let failure = await work() else {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                success?()
                return
            }
            self?.showError("Couldn't Finish", failure)
        }
    }

    private func showError(_ title: String, _ message: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func push() { run { [controller] in await controller.push() } }
    private func pull() { run { [controller] in await controller.pull() } }

    private func stage(_ row: SourceControlChanges.Row) { run { [controller] in await controller.stage([row.path]) } }
    private func unstage(_ row: SourceControlChanges.Row) { run { [controller] in await controller.unstage([row.path]) } }

    private func stageAll(_ section: SourceControlChanges.Section) {
        let paths = section.rows.map(\.path)
        if section.group == .staged {
            run { [controller] in await controller.unstage(paths) }
        } else {
            run { [controller] in await controller.stage(paths) }
        }
    }

    /// Asks first: discarding can't be undone.
    private func confirmDiscard(_ row: SourceControlChanges.Row, from source: UIView?, completion: ((Bool) -> Void)? = nil) {
        let alert = UIAlertController(title: "Discard Changes?", message: SourceControlChanges.discardMessage([row.path]),
                                      preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Discard", style: .destructive) { [weak self] _ in
            completion?(true)
            self?.run { [controller = self?.controller] in await controller?.discard([row.path]) }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completion?(false) })
        alert.popoverPresentationController?.sourceView = source ?? view
        present(alert, animated: true)
    }

    private func showCommit() {
        present(CommitViewController(controller: controller).inSheet(), animated: true)
    }

    private func showHistory() {
        navigationController?.pushViewController(GitHistoryViewController(server: controller.server, repository: controller.repository),
                                                 animated: true)
    }

    private func showPullRequests() {
        navigationController?.pushViewController(PullRequestsViewController(controller: controller), animated: true)
    }

    // MARK: Table

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .branch: 3
        case .empty: 1
        case .group(let group): group.rows.count
        }
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard case .group(let group) = sections[section] else { return nil }
        return GroupHeader(group: group) { [weak self] in self?.stageAll(group) }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        cell.accessoryType = .none
        cell.selectionStyle = .default
        switch sections[indexPath.section] {
        case .branch:
            var content = UIListContentConfiguration.subtitleCell()
            switch indexPath.row {
            case 0:
                let summary = controller.summary
                content.text = summary?.branch ?? summary?.head.map { "Detached at \($0.prefix(7))" } ?? "No Branch"
                content.secondaryText = summary.map(GitBranchLine.describe)
                content.image = AppIcon.gitBranch.systemImage
                content.secondaryTextProperties.color = .secondaryLabel
                cell.selectionStyle = .none
                cell.accessibilityLabel = "Branch \(content.text ?? ""), \(content.secondaryText ?? "")"
            case 1:
                content = .cell()
                content.text = "Pull Requests"
                content.image = AppIcon.github.systemImage
                cell.accessoryType = .disclosureIndicator
            default:
                content = .cell()
                content.text = "History"
                content.image = AppIcon.history.systemImage
                cell.accessoryType = .disclosureIndicator
            }
            content.imageProperties.tintColor = TabTheme.accent
            cell.contentConfiguration = content
        case .empty:
            var empty = UIContentUnavailableConfiguration.empty()
            empty.image = AppIcon.circleCheck.systemImage
            empty.text = "No Changes"
            empty.secondaryText = "Edits to files in this repository appear here."
            cell.contentConfiguration = empty
            cell.selectionStyle = .none
        case .group(let group):
            let row = group.rows[indexPath.row]
            cell.contentConfiguration = Self.content(row)
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityLabel = "\((row.path as NSString).lastPathComponent), \(row.statusName)"
            cell.accessibilityHint = "Opens its diff. Swipe for actions."
        }
        return cell
    }

    static func content(_ row: SourceControlChanges.Row) -> UIListContentConfiguration {
        var content = UIListContentConfiguration.subtitleCell()
        content.text = (row.path as NSString).lastPathComponent
        let detail = NSMutableAttributedString(string: "\(row.letter)  ", attributes: [
            .foregroundColor: letterColor(row), .font: UIFont.monospacedSystemFont(
                ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .semibold),
        ])
        if let additions = row.additions, additions > 0 {
            detail.append(NSAttributedString(string: "+\(additions) ", attributes: [.foregroundColor: TabTheme.success]))
        }
        if let deletions = row.deletions, deletions > 0 {
            detail.append(NSAttributedString(string: "−\(deletions) ", attributes: [.foregroundColor: TabTheme.danger]))
        }
        let folder = (row.path as NSString).deletingLastPathComponent
        if !folder.isEmpty { detail.append(NSAttributedString(string: folder, attributes: [.foregroundColor: UIColor.secondaryLabel])) }
        content.secondaryAttributedText = detail
        content.secondaryTextProperties.lineBreakMode = .byTruncatingMiddle
        content.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
        content.image = FileIcon.image(for: row.path, side: 22)
        return content
    }

    private static func letterColor(_ row: SourceControlChanges.Row) -> UIColor {
        switch row.letter {
        case "U" where row.group == .conflicts: TabTheme.danger
        case "A", "?", "U": TabTheme.success
        case "D": TabTheme.danger
        case "R", "C": TabTheme.accent
        default: TabTheme.warning
        }
    }

    private func row(at indexPath: IndexPath) -> SourceControlChanges.Row? {
        guard sections.indices.contains(indexPath.section), case .group(let group) = sections[indexPath.section],
              group.rows.indices.contains(indexPath.row) else { return nil }
        return group.rows[indexPath.row]
    }

    override func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        switch sections[indexPath.section] {
        case .branch: indexPath.row > 0
        case .empty: false
        case .group: true
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if case .branch = sections[indexPath.section] {
            if indexPath.row == 1 { showPullRequests() } else if indexPath.row == 2 { showHistory() }
            return
        }
        guard let row = row(at: indexPath) else { return }
        navigationController?.pushViewController(GitDiffViewController(controller: controller, row: row), animated: true)
    }

    override func tableView(_ tableView: UITableView,
                            leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let row = row(at: indexPath) else { return nil }
        let action: UIContextualAction
        if row.group == .staged {
            action = UIContextualAction(style: .normal, title: "Unstage") { [weak self] _, _, done in
                self?.unstage(row)
                done(true)
            }
            action.image = AppIcon.minus.systemImage
            action.backgroundColor = TabTheme.warning
        } else {
            action = UIContextualAction(style: .normal, title: "Stage") { [weak self] _, _, done in
                self?.stage(row)
                done(true)
            }
            action.image = AppIcon.plus.systemImage
            action.backgroundColor = TabTheme.success
        }
        return UISwipeActionsConfiguration(actions: [action])
    }

    override func tableView(_ tableView: UITableView,
                            trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let row = row(at: indexPath), row.group != .staged else { return nil }
        let discard = UIContextualAction(style: .destructive, title: "Discard") { [weak self] _, view, done in
            self?.confirmDiscard(row, from: view) { _ in done(false) }
        }
        discard.image = AppIcon.reset.systemImage
        let configuration = UISwipeActionsConfiguration(actions: [discard])
        configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                            point: CGPoint) -> UIContextMenuConfiguration? {
        guard let row = row(at: indexPath) else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            var actions: [UIMenuElement] = []
            if row.group == .staged {
                actions.append(UIAction(title: "Unstage", image: AppIcon.minus.systemImage) { _ in self?.unstage(row) })
            } else {
                actions.append(UIAction(title: "Stage", image: AppIcon.plus.systemImage) { _ in self?.stage(row) })
            }
            actions.append(UIAction(title: "Copy Path", image: AppIcon.copy.systemImage) { _ in
                UIPasteboard.general.string = row.path
            })
            if row.group != .staged {
                actions.append(UIAction(title: "Discard Changes…", image: AppIcon.reset.systemImage, attributes: .destructive) { _ in
                    self?.confirmDiscard(row, from: self?.tableView.cellForRow(at: indexPath))
                })
            }
            return UIMenu(children: actions)
        })
    }
}

/// A group's title and count, with Stage All or Unstage All.
private final class GroupHeader: UIView {
    init(group: SourceControlChanges.Section, onBulk: @escaping () -> Void) {
        super.init(frame: .zero)
        let label = UILabel()
        label.text = "\(group.group.title) (\(group.rows.count))"
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.accessibilityTraits = .header
        var configuration = UIButton.Configuration.plain()
        configuration.title = group.group == .staged ? "Unstage All" : "Stage All"
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 0)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .preferredFont(forTextStyle: .footnote)
            return attributes
        }
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in onBulk() })
        button.isHidden = group.group == .conflicts
        let stack = UIStackView(arrangedSubviews: [label, UIView(), button])
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}
