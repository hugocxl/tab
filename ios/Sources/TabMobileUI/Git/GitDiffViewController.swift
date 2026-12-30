import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// One changed file's diff, of the index for a staged row and of the working
/// tree otherwise, in a monospaced font that follows Dynamic Type. Stage,
/// unstage and discard are in the bar's menu.
final class GitDiffViewController: UITableViewController {
    private let controller: SourceControlController
    private let row: SourceControlChanges.Row
    private var diff: GitDiff?
    /// Untracked files have no diff in Git; their content shows as added lines.
    private var untrackedLines: [String]?

    init(controller: SourceControlController, row: SourceControlChanges.Row) {
        self.controller = controller
        self.row = row
        super.init(style: .plain)
        title = (row.path as NSString).lastPathComponent
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        let folder = (row.path as NSString).deletingLastPathComponent
        navigationItem.subtitle = [row.group.title, folder.isEmpty ? nil : folder].compactMap { $0 }.joined(separator: " · ")
        tableView.separatorStyle = .none
        tableView.allowsSelection = false
        tableView.register(DiffRowCell.self, forCellReuseIdentifier: "line")
        tableView.accessibilityLabel = "Diff of \(row.path)"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "More", image: AppIcon.ellipsis.systemImage, menu: menu())
        navigationItem.rightBarButtonItem?.accessibilityLabel = "More"
        load()
    }

    private func menu() -> UIMenu {
        var actions: [UIMenuElement] = []
        let row = row
        if row.group == .staged {
            actions.append(UIAction(title: "Unstage", image: AppIcon.minus.systemImage) { [weak self] _ in
                self?.finish { [controller = self?.controller] in await controller?.unstage([row.path]) }
            })
        } else {
            actions.append(UIAction(title: "Stage", image: AppIcon.plus.systemImage) { [weak self] _ in
                self?.finish { [controller = self?.controller] in await controller?.stage([row.path]) }
            })
        }
        actions.append(UIAction(title: "Copy Path", image: AppIcon.copy.systemImage) { _ in UIPasteboard.general.string = row.path })
        if row.group != .staged {
            actions.append(UIAction(title: "Discard Changes…", image: AppIcon.reset.systemImage, attributes: .destructive) { [weak self] _ in
                self?.confirmDiscard()
            })
        }
        return UIMenu(children: actions)
    }

    /// Runs a change to this file and goes back to the list, which shows the result.
    private func finish(_ work: @escaping () async -> String?) {
        Task { [weak self] in
            if let failure = await work() {
                let alert = UIAlertController(title: "Couldn't Finish", message: failure, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                self?.present(alert, animated: true)
                return
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            self?.navigationController?.popViewController(animated: true)
        }
    }

    private func confirmDiscard() {
        let row = row
        let alert = UIAlertController(title: "Discard Changes?", message: SourceControlChanges.discardMessage([row.path]),
                                      preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Discard", style: .destructive) { [weak self] _ in
            self?.finish { [controller = self?.controller] in await controller?.discard([row.path]) }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItem
        present(alert, animated: true)
    }

    private func load() {
        var loading = UIContentUnavailableConfiguration.loading()
        loading.text = "Loading the Diff"
        contentUnavailableConfiguration = loading
        Task { [weak self] in
            guard let self else { return }
            do {
                if row.group == .untracked {
                    let folder = FolderController(server: controller.server, repository: controller.repository, path: "")
                    let content = try await folder.read(row.path)
                    untrackedLines = Array(content.content.components(separatedBy: "\n").prefix(5_000))
                    show(nil)
                } else {
                    show(try await controller.diff(row.path, staged: row.staged))
                }
            } catch {
                var failed = UIContentUnavailableConfiguration.empty()
                failed.image = AppIcon.triangleAlert.systemImage
                failed.text = "Couldn't Load the Diff"
                failed.secondaryText = error.localizedDescription
                contentUnavailableConfiguration = failed
            }
        }
    }

    private func show(_ diff: GitDiff?) {
        self.diff = diff
        if untrackedLines == nil, diff == nil || diff?.binary == true || diff?.rows.isEmpty == true {
            var empty = UIContentUnavailableConfiguration.empty()
            empty.image = AppIcon.file.systemImage
            empty.text = diff?.binary == true ? "Binary File" : "No Changes to Show"
            empty.secondaryText = diff?.binary == true ? "Its changes can't be shown as lines." : nil
            contentUnavailableConfiguration = empty
            return
        }
        contentUnavailableConfiguration = nil
        if diff?.truncated == true {
            let note = UILabel()
            note.text = "This diff is cut short. The rest is on the Mac."
            note.font = .preferredFont(forTextStyle: .footnote)
            note.adjustsFontForContentSizeCategory = true
            note.textColor = .secondaryLabel
            note.textAlignment = .center
            note.numberOfLines = 0
            note.frame = CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 60)
            tableView.tableFooterView = note
        }
        tableView.reloadData()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        untrackedLines?.count ?? diff?.rows.count ?? 0
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "line", for: indexPath)
        guard let cell = cell as? DiffRowCell else { return cell }
        if let untrackedLines {
            let line = UInt64(indexPath.row + 1)
            cell.configure(GitDiffRow(kind: .addition, oldLineNumber: nil, newLineNumber: line, text: "+" + untrackedLines[indexPath.row]))
        } else if let diff {
            cell.configure(diff.rows[indexPath.row])
        }
        return cell
    }
}

/// One line of a diff: its old and new line numbers, then its text, tinted
/// by whether it was added or removed.
final class DiffRowCell: UITableViewCell {
    private let numbers = UILabel()
    private let line = UILabel()

    static var font: UIFont {
        UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 12, weight: .regular))
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        for label in [numbers, line] {
            label.font = Self.font
            label.adjustsFontForContentSizeCategory = true
            label.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(label)
        }
        numbers.textColor = .tertiaryLabel
        numbers.textAlignment = .right
        numbers.setContentCompressionResistancePriority(.required, for: .horizontal)
        line.numberOfLines = 0
        line.lineBreakMode = .byCharWrapping
        NSLayoutConstraint.activate([
            numbers.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 8),
            numbers.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 1),
            line.leadingAnchor.constraint(equalTo: numbers.trailingAnchor, constant: 8),
            line.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            line.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 1),
            line.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ row: GitDiffRow) {
        let old = row.oldLineNumber.map(String.init) ?? ""
        let new = row.newLineNumber.map(String.init) ?? ""
        // Fixed-width columns keep every line's text aligned in a monospaced font.
        numbers.text = row.kind == .hunk ? "" : Self.pad(old) + " " + Self.pad(new)
        let marker: String
        switch row.kind {
        case .addition:
            marker = "+"
            backgroundColor = TabTheme.diffAdd.withAlphaComponent(0.16)
            line.textColor = .label
        case .deletion:
            marker = "−"
            backgroundColor = TabTheme.diffRemove.withAlphaComponent(0.16)
            line.textColor = .label
        case .hunk:
            marker = ""
            backgroundColor = .secondarySystemBackground
            line.textColor = .secondaryLabel
        default:
            marker = " "
            backgroundColor = .clear
            line.textColor = .label
        }
        // The row's text starts with the diff's own marker, which the wider one here replaces.
        let text = row.kind == .hunk ? row.text : String(row.text.dropFirst())
        line.text = row.kind == .hunk ? text : marker + " " + text
        isAccessibilityElement = true
        accessibilityLabel = [row.kind == .addition ? "Added" : row.kind == .deletion ? "Removed" : nil,
                              row.newLineNumber.map { "line \($0)" } ?? row.oldLineNumber.map { "old line \($0)" },
                              text].compactMap { $0 }.joined(separator: ", ")
    }

    private static func pad(_ number: String) -> String {
        String(repeating: " ", count: max(0, 4 - number.count)) + number
    }
}
