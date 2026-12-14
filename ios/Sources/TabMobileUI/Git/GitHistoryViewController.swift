import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// The repository's commits, newest first, a page at a time; each opens its
/// details.
final class GitHistoryViewController: UITableViewController {
    private let history: GitHistoryController
    private let dates = RelativeDateTimeFormatter()

    init(server: ServerModel, repository: RepositoryId) {
        history = GitHistoryController(server: server, repository: repository)
        super.init(style: .plain)
        title = "History"
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        if navigationController?.viewControllers.first === self {
            navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
                self?.dismiss(animated: true)
            })
        }
        dates.unitsStyle = .short
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "commit")
        refreshControl = UIRefreshControl(frame: .zero, primaryAction: UIAction { [weak self] _ in self?.reload() })
        reload()
    }

    private func reload() {
        Task { [weak self] in
            await self?.history.reload()
            self?.refreshControl?.endRefreshing()
        }
    }

    override func updateProperties() {
        super.updateProperties()
        let commits = history.commits
        let failure = history.failure
        let loading = history.loading
        if commits.isEmpty {
            if let failure {
                var failed = UIContentUnavailableConfiguration.empty()
                failed.image = AppIcon.triangleAlert.systemImage
                failed.text = "Couldn't Read the History"
                failed.secondaryText = failure
                var retry = UIButton.Configuration.borderedProminent()
                retry.title = "Try Again"
                failed.button = retry
                failed.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.reload() }
                contentUnavailableConfiguration = failed
            } else if loading {
                var spinner = UIContentUnavailableConfiguration.loading()
                spinner.text = "Loading Commits"
                contentUnavailableConfiguration = spinner
            } else {
                var empty = UIContentUnavailableConfiguration.empty()
                empty.image = AppIcon.history.systemImage
                empty.text = "No Commits Yet"
                contentUnavailableConfiguration = empty
            }
        } else {
            contentUnavailableConfiguration = nil
        }
        tableView.reloadData()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { history.commits.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "commit", for: indexPath)
        let commit = history.commits[indexPath.row]
        var content = UIListContentConfiguration.subtitleCell()
        content.text = commit.subject
        content.textProperties.numberOfLines = 2
        let refs = GitHistory.refLabels(commit)
        let when = GitHistory.date(commit).map { dates.localizedString(for: $0, relativeTo: Date()) }
        let detail = NSMutableAttributedString(string: commit.shortHash, attributes: [
            .font: UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 12, weight: .regular)),
        ])
        detail.append(NSAttributedString(string: " · " + [commit.authorName, when].compactMap { $0 }.joined(separator: " · ")))
        if !refs.isEmpty {
            detail.append(NSAttributedString(string: "  " + refs.joined(separator: ", "), attributes: [.foregroundColor: TabTheme.accent]))
        }
        content.secondaryAttributedText = detail
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.accessibilityLabel = [commit.subject, refs.isEmpty ? nil : refs.joined(separator: ", "), commit.authorName, when]
            .compactMap { $0 }.joined(separator: ", ")
        if indexPath.row >= history.commits.count - 10 {
            Task { [history] in await history.loadMore() }
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        navigationController?.pushViewController(CommitDetailViewController(commit: history.commits[indexPath.row]), animated: true)
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                            point: CGPoint) -> UIContextMenuConfiguration? {
        let commit = history.commits[indexPath.row]
        return UIContextMenuConfiguration(actionProvider: { _ in
            UIMenu(children: [
                UIAction(title: "Copy Hash", image: AppIcon.copy.systemImage) { _ in UIPasteboard.general.string = commit.hash },
                UIAction(title: "Copy Subject", image: AppIcon.copy.systemImage) { _ in UIPasteboard.general.string = commit.subject },
            ])
        })
    }
}

/// One commit: its subject, hash, author, date, parents and refs, each copyable.
final class CommitDetailViewController: UITableViewController {
    private let commit: GitCommit
    private var rows: [(title: String, value: String, monospaced: Bool)] = []

    init(commit: GitCommit) {
        self.commit = commit
        super.init(style: .insetGrouped)
        title = commit.shortHash
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        let date = GitHistory.date(commit).map { $0.formatted(date: .abbreviated, time: .shortened) } ?? commit.authorDate
        rows = [("Subject", commit.subject, false), ("Commit", commit.hash, true), ("Author", commit.authorName, false),
                ("Date", date, false)]
        if !commit.parentHashes.isEmpty {
            rows.append((commit.parentHashes.count == 1 ? "Parent" : "Parents",
                         commit.parentHashes.map { String($0.prefix(10)) }.joined(separator: "\n"), true))
        }
        let refs = GitHistory.refLabels(commit)
        if !refs.isEmpty { rows.append(("Branches and Tags", refs.joined(separator: "\n"), false)) }
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        "Tap a row to copy it."
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
        let row = rows[indexPath.row]
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.textProperties.font = .preferredFont(forTextStyle: .footnote)
        content.textProperties.color = .secondaryLabel
        content.secondaryText = row.value
        content.secondaryTextProperties.font = row.monospaced
            ? UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 15, weight: .regular))
            : .preferredFont(forTextStyle: .body)
        content.secondaryTextProperties.color = .label
        content.secondaryTextProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.accessibilityHint = "Copies it"
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let row = rows[indexPath.row]
        UIPasteboard.general.string = row.title == "Commit" ? commit.hash : row.value
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        UIAccessibility.post(notification: .announcement, argument: "Copied")
    }
}
