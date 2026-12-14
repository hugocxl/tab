import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A thread's lane, read-only: for each repository it works in, how far its branch
/// is ahead of and behind its base, what changed, and each file's diff, as the
/// desktop's `tab thread status` and `tab thread diff` report them.
final class LaneReviewViewController: UITableViewController {
    private let server: ServerModel
    private let project: ProjectId
    private let thread: ProjectThread
    private var lanes: [Lane] = []

    /// One repository of the lane, with its status and diff once read.
    private struct Lane {
        var repository: RepositoryId
        var name: String
        var branches: String?
        var status: ProjectLaneStatus?
        var stat: String?
        var files: [LaneDiffFile]
        var truncated: Bool
    }

    private enum Row {
        case status, stat, file(LaneDiffFile)
    }

    init(server: ServerModel, project: ProjectId, thread: ProjectThread) {
        self.server = server
        self.project = project
        self.thread = thread
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Lane"
        navigationItem.subtitle = ProjectThreadPresentation.title(thread)
        navigationItem.largeTitleDisplayMode = .never
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self] _ in self?.load() }, for: .valueChanged)
        refreshControl = refresh
        var loading = UIContentUnavailableConfiguration.loading()
        loading.text = "Reading the lane"
        contentUnavailableConfiguration = loading
        load()
    }

    /// Reads the lane's status and diff together.
    private func load() {
        Task { [weak self] in
            guard let self else { return }
            let server = server, project = project, thread = thread
            async let statusReply = server.projectRequest(.laneStatus(project: project, thread: thread.id))
            async let diffReply = server.projectRequest(.threadDiff(project: project, thread: thread.id))
            do {
                let (status, diff) = try await (statusReply, diffReply)
                guard case .lanes(let statuses) = status, case .diff(let diffs) = diff else {
                    throw ConnectError.failed("The server gave an unexpected answer.")
                }
                show(statuses: statuses, diffs: diffs)
            } catch {
                var failed = UIContentUnavailableConfiguration.empty()
                failed.image = UIImage(systemName: "exclamationmark.triangle")
                failed.text = "Couldn't Read the Lane"
                failed.secondaryText = ProjectFormat.message(error)
                var button = UIButton.Configuration.glass()
                button.title = "Try Again"
                failed.button = button
                failed.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.load() }
                contentUnavailableConfiguration = failed
            }
            refreshControl?.endRefreshing()
        }
    }

    private func show(statuses: [ProjectLaneStatus], diffs: [ProjectLaneDiff]) {
        var next: [Lane] = statuses.map { status in
            let diff = diffs.first { $0.repository == status.lane.repository }
            return Lane(repository: status.lane.repository,
                        name: server.repositoryName(status.lane.repository) ?? status.lane.name,
                        branches: ProjectLanePresentation.branches(branch: status.lane.branch, base: status.lane.base),
                        status: status, stat: diff?.stat, files: diff.map { LaneDiffFile.files($0.diff) } ?? [],
                        truncated: diff?.truncated ?? false)
        }
        // A diff whose repository the status left out still shows.
        for diff in diffs where !statuses.contains(where: { $0.lane.repository == diff.repository }) {
            next.append(Lane(repository: diff.repository, name: server.repositoryName(diff.repository) ?? diff.name,
                             branches: ProjectLanePresentation.branches(branch: diff.branch, base: diff.base), status: nil,
                             stat: diff.stat, files: LaneDiffFile.files(diff.diff), truncated: diff.truncated))
        }
        lanes = next
        if next.isEmpty {
            var empty = UIContentUnavailableConfiguration.empty()
            empty.image = AppIcon.gitBranch.systemImage
            empty.text = "No Lane"
            empty.secondaryText = "This thread works in the project folder."
            contentUnavailableConfiguration = empty
        } else {
            contentUnavailableConfiguration = nil
        }
        tableView.reloadData()
    }

    private func rows(_ lane: Lane) -> [Row] {
        var rows: [Row] = lane.status == nil ? [] : [.status]
        if let stat = lane.stat?.trimmingCharacters(in: .whitespacesAndNewlines), !stat.isEmpty { rows.append(.stat) }
        return rows + lane.files.map(Row.file)
    }

    // MARK: Table

    override func numberOfSections(in tableView: UITableView) -> Int { lanes.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows(lanes[section]).count }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        let lane = lanes[section]
        return [lane.name, lane.branches].compactMap { $0 }.joined(separator: " · ")
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        lanes[section].truncated ? "This diff is cut short. The rest of it is on the Mac." : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let lane = lanes[indexPath.section]
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        cell.selectionStyle = .none
        switch rows(lane)[indexPath.row] {
        case .status:
            if let status = lane.status {
                content.text = ProjectLanePresentation.summary(status)
                content.secondaryText = status.lane.directory
                content.image = (status.merged ? AppIcon.circleCheck : AppIcon.gitBranch).systemImage
                content.imageProperties.tintColor = status.merged ? TabTheme.success : TabTheme.fgMuted
            }
        case .stat:
            content = UIListContentConfiguration.cell()
            content.text = lane.stat?.trimmingCharacters(in: .whitespacesAndNewlines)
            let size = UIFont.preferredFont(forTextStyle: .footnote).pointSize
            content.textProperties.font = UIFontMetrics(forTextStyle: .footnote)
                .scaledFont(for: .monospacedSystemFont(ofSize: size, weight: .regular))
            content.textProperties.color = .secondaryLabel
        case .file(let file):
            content = UIListContentConfiguration.valueCell()
            content.text = file.path.isEmpty ? "Changes" : file.path
            content.textProperties.numberOfLines = 2
            content.textProperties.lineBreakMode = .byTruncatingHead
            content.secondaryText = "+\(file.diff.additions) −\(file.diff.deletions)"
            content.image = FileIcon.image(for: file.path)
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityLabel = "\(content.text ?? ""), \(file.diff.additions) added, \(file.diff.deletions) removed"
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard case .file(let file) = rows(lanes[indexPath.section])[indexPath.row] else { return }
        navigationController?.pushViewController(LaneDiffViewController(file: file), animated: true)
    }
}

/// One file of a lane's diff, read-only: line numbers beside each line, added and
/// removed lines tinted.
final class LaneDiffViewController: UIViewController, UITableViewDataSource {
    private let file: LaneDiffFile
    private let table = UITableView(frame: .zero, style: .plain)

    init(file: LaneDiffFile) {
        self.file = file
        super.init(nibName: nil, bundle: nil)
        title = file.path.isEmpty ? "Changes" : (file.path as NSString).lastPathComponent
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.largeTitleDisplayMode = .never
        let folder = (file.path as NSString).deletingLastPathComponent
        navigationItem.subtitle = folder.isEmpty ? nil : folder
        table.dataSource = self
        table.separatorStyle = .none
        table.allowsSelection = false
        table.register(LaneDiffLineCell.self, forCellReuseIdentifier: "line")
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.topAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        if file.diff.binary || file.diff.rows.isEmpty {
            var empty = UIContentUnavailableConfiguration.empty()
            empty.image = AppIcon.file.systemImage
            empty.text = file.diff.binary ? "Binary File" : "No Changes"
            empty.secondaryText = file.diff.binary ? "Its changes can't be shown as lines." : nil
            contentUnavailableConfiguration = empty
        }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { file.diff.rows.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "line", for: indexPath)
        (cell as? LaneDiffLineCell)?.configure(file.diff.rows[indexPath.row])
        return cell
    }
}

/// One line of a diff: its old and new line numbers, then its text, tinted by
/// whether it was added or removed.
private final class LaneDiffLineCell: UITableViewCell {
    private let numbers = UILabel()
    private let line = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        let metrics = UIFontMetrics(forTextStyle: .footnote)
        let font = metrics.scaledFont(for: .monospacedSystemFont(ofSize: 12, weight: .regular))
        for label in [numbers, line] {
            label.font = font
            label.adjustsFontForContentSizeCategory = true
            label.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(label)
        }
        numbers.textColor = .tertiaryLabel
        numbers.textAlignment = .right
        line.numberOfLines = 0
        line.lineBreakMode = .byCharWrapping
        NSLayoutConstraint.activate([
            numbers.widthAnchor.constraint(equalToConstant: metrics.scaledValue(for: 72)),
            numbers.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 8),
            numbers.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 1),
            line.leadingAnchor.constraint(equalTo: numbers.trailingAnchor, constant: 10),
            line.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            line.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 1),
            line.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ row: GitDiffRow) {
        let old = row.oldLineNumber.map(String.init) ?? ""
        let new = row.newLineNumber.map(String.init) ?? ""
        numbers.text = row.kind == .hunk ? "" : "\(old.padding(toLength: 4, withPad: " ", startingAt: 0)) \(new)"
        line.text = row.text.isEmpty ? " " : row.text
        switch row.kind {
        case .addition:
            backgroundColor = UIColor.systemGreen.withAlphaComponent(0.14)
            line.textColor = .label
        case .deletion:
            backgroundColor = UIColor.systemRed.withAlphaComponent(0.14)
            line.textColor = .label
        case .hunk:
            backgroundColor = .secondarySystemBackground
            line.textColor = .secondaryLabel
        default:
            backgroundColor = .clear
            line.textColor = .label
        }
        accessibilityLabel = [row.kind == .addition ? "Added" : row.kind == .deletion ? "Removed" : nil,
                              row.newLineNumber.map { "line \($0)" } ?? row.oldLineNumber.map { "old line \($0)" },
                              row.text].compactMap { $0 }.joined(separator: ", ")
    }
}
