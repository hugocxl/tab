import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A Mac's diff pane, read-only: one file's working tree or staged changes,
/// as the Mac's diff pane reads them, line by line with old and new numbers.
/// Pull down to read it again.
final class DiffPaneViewController: UIViewController, UITableViewDataSource {
    let server: ServerModel
    let repository: RepositoryId
    let path: String
    let staged: Bool
    private let table = UITableView(frame: .zero, style: .plain)
    private var diff: GitDiff?
    private var font = CodeLineCell.font
    private var digits = 1
    private var loading: Task<Void, Never>?

    init(server: ServerModel, repository: RepositoryId, path: String, staged: Bool) {
        self.server = server
        self.repository = repository
        self.path = path
        self.staged = staged
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit { loading?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        table.dataSource = self
        table.separatorStyle = .none
        table.allowsSelection = false
        table.register(CodeLineCell.self, forCellReuseIdentifier: CodeLineCell.reuseIdentifier)
        table.translatesAutoresizingMaskIntoConstraints = false
        table.refreshControl = UIRefreshControl(frame: .zero, primaryAction: UIAction { [weak self] _ in self?.load() })
        table.accessibilityLabel = "Changes in \(PaneViewers.displayName(path, staged: staged))"
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.topAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.font = CodeLineCell.font
            self.table.reloadData()
        }
        load()
    }

    override func contentScrollView(for edge: NSDirectionalRectEdge) -> UIScrollView? { table }

    private func load() {
        if diff == nil {
            var configuration = UIContentUnavailableConfiguration.loading()
            configuration.text = "Loading the changes"
            contentUnavailableConfiguration = configuration
        }
        loading?.cancel()
        loading = Task { [weak self] in
            guard let self else { return }
            do {
                let diff = try await server.fileDiff(path, staged: staged, in: repository)
                guard !Task.isCancelled else { return }
                show(diff)
            } catch {
                guard !Task.isCancelled else { return }
                table.refreshControl?.endRefreshing()
                var failed = UIContentUnavailableConfiguration.empty()
                failed.image = AppIcon.circleAlert.systemImage
                failed.text = "Couldn't Load the Changes"
                failed.secondaryText = error.localizedDescription
                failed.button = .plain()
                failed.button.title = "Try Again"
                failed.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.load() }
                contentUnavailableConfiguration = failed
            }
        }
    }

    private func show(_ diff: GitDiff) {
        table.refreshControl?.endRefreshing()
        self.diff = diff
        let widest = diff.rows.map { max($0.oldLineNumber ?? 0, $0.newLineNumber ?? 0) }.max() ?? 0
        digits = String(widest).count
        guard !diff.binary, !diff.rows.isEmpty else {
            var empty = UIContentUnavailableConfiguration.empty()
            empty.image = AppIcon.diff.systemImage
            empty.text = diff.binary ? "Binary File" : "No Changes"
            empty.secondaryText = diff.binary
                ? "Its changes can't be shown as lines."
                : staged ? "Nothing in this file is staged." : "This file matches its last commit."
            contentUnavailableConfiguration = empty
            table.reloadData()
            return
        }
        contentUnavailableConfiguration = nil
        table.tableHeaderView = summary(diff)
        table.reloadData()
    }

    /// The counts of added and removed lines above the rows, and a note when
    /// the diff was cut short.
    private func summary(_ diff: GitDiff) -> UIView {
        let label = UILabel()
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        let text = NSMutableAttributedString(string: "+\(diff.additions)", attributes: [.foregroundColor: TabTheme.success])
        text.append(NSAttributedString(string: "  −\(diff.deletions)", attributes: [.foregroundColor: TabTheme.danger]))
        if staged { text.append(NSAttributedString(string: "  Staged", attributes: [.foregroundColor: TabTheme.fgMuted])) }
        if diff.truncated {
            text.append(NSAttributedString(string: "\nThis diff is cut short. The rest of it is on the Mac.",
                                           attributes: [.foregroundColor: TabTheme.fgMuted]))
        }
        label.attributedText = text
        label.accessibilityLabel = "\(diff.additions) lines added, \(diff.deletions) removed" + (diff.truncated ? ", cut short" : "")
        let width = max(table.bounds.width, 320)
        let size = label.sizeThatFits(CGSize(width: width - 32, height: .greatestFiniteMagnitude))
        let header = UIView(frame: CGRect(x: 0, y: 0, width: width, height: size.height + 16))
        label.frame = CGRect(x: 16, y: 8, width: width - 32, height: size.height)
        label.autoresizingMask = [.flexibleWidth]
        header.addSubview(label)
        return header
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { diff?.rows.count ?? 0 }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: CodeLineCell.reuseIdentifier, for: indexPath)
        guard let diff, let cell = cell as? CodeLineCell else { return cell }
        let row = diff.rows[indexPath.row]
        let (text, background, spoken) = Self.render(row, font: font)
        let pad = { (number: UInt64?) in (number.map(String.init) ?? "").leftPadded(to: self.digits) }
        let numbers = row.kind == .hunk ? "" : "\(pad(row.oldLineNumber)) \(pad(row.newLineNumber))"
        cell.configure(number: numbers, text: text, digits: digits * 2 + 1, font: font, background: background)
        cell.accessibilityLabel = spoken
        return cell
    }

    /// A row's text, tinted by whether it was added or removed, its
    /// background and what VoiceOver reads.
    private static func render(_ row: GitDiffRow, font: UIFont) -> (NSAttributedString, UIColor, String) {
        var color = UIColor.label
        var background = UIColor.clear
        var spoken: String?
        switch row.kind {
        case .addition:
            background = TabTheme.diffAdd.withAlphaComponent(0.16)
            spoken = "Added"
        case .deletion:
            background = TabTheme.diffRemove.withAlphaComponent(0.16)
            spoken = "Removed"
        case .hunk:
            color = TabTheme.fgMuted
            background = .secondarySystemBackground
        default:
            break
        }
        let text = NSAttributedString(string: row.text, attributes: [.font: font, .foregroundColor: color])
        let line = row.newLineNumber.map { "line \($0)" } ?? row.oldLineNumber.map { "old line \($0)" }
        return (text, background, [spoken, line, row.text].compactMap { $0 }.joined(separator: ", "))
    }
}

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}

extension PaneViewers {
    /// A diff pane's file as people name it: its file name, marked when staged.
    static func displayName(_ path: String, staged: Bool) -> String {
        let name = (path as NSString).lastPathComponent
        return staged ? "\(name), staged" : name
    }
}
