import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// What a file search found: files by name, or matching lines grouped by
/// file with the match highlighted. Choosing one opens it, at the line for a
/// content match.
final class FileSearchResultsViewController: UITableViewController {
    private let search: FileSearchController
    private let open: (_ path: String, _ line: Int?) -> Void
    var mode: FileSearchController.Mode = .names {
        didSet { if mode != oldValue { setNeedsUpdateProperties() } }
    }

    init(search: FileSearchController, open: @escaping (_ path: String, _ line: Int?) -> Void) {
        self.search = search
        self.open = open
        super.init(style: .plain)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "result")
        tableView.keyboardDismissMode = .onDrag
    }

    override func updateProperties() {
        super.updateProperties()
        switch search.results {
        case .idle:
            var hint = UIContentUnavailableConfiguration.empty()
            hint.image = AppIcon.search.systemImage
            hint.text = mode == .names ? "Find a File" : "Find in Files"
            hint.secondaryText = mode == .names ? "Type part of a file's name." : "Type text to find in this repository's files."
            contentUnavailableConfiguration = hint
        case .searching:
            var loading = UIContentUnavailableConfiguration.loading()
            loading.text = "Searching"
            contentUnavailableConfiguration = loading
        case .failed(let message):
            var failed = UIContentUnavailableConfiguration.empty()
            failed.image = AppIcon.triangleAlert.systemImage
            failed.text = "Couldn't Search"
            failed.secondaryText = message
            contentUnavailableConfiguration = failed
        case .names(let paths):
            contentUnavailableConfiguration = paths.isEmpty ? UIContentUnavailableConfiguration.search() : nil
        case .contents(let found):
            contentUnavailableConfiguration = found.files.isEmpty ? UIContentUnavailableConfiguration.search() : nil
        }
        tableView.reloadData()
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        switch search.results {
        case .names: 1
        case .contents(let found): found.files.count
        default: 0
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch search.results {
        case .names(let paths): paths.count
        case .contents(let found): found.files[section].matches.count
        default: 0
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard case .contents(let found) = search.results else { return nil }
        return found.files[section].path
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard case .contents(let found) = search.results, found.truncated, section == found.files.count - 1 else { return nil }
        return "Some matches were left out. Narrow the search to see them."
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "result", for: indexPath)
        switch search.results {
        case .names(let paths):
            let path = paths[indexPath.row]
            var content = UIListContentConfiguration.subtitleCell()
            content.text = (path as NSString).lastPathComponent
            content.secondaryText = (path as NSString).deletingLastPathComponent
            content.secondaryTextProperties.color = .secondaryLabel
            content.secondaryTextProperties.lineBreakMode = .byTruncatingMiddle
            content.image = FileIcon.image(for: path, side: 22)
            cell.contentConfiguration = content
            cell.accessibilityLabel = path
        case .contents(let found):
            let file = found.files[indexPath.section]
            let match = file.matches[indexPath.row]
            var content = UIListContentConfiguration.subtitleCell()
            content.attributedText = Self.preview(match)
            content.textProperties.numberOfLines = 2
            content.secondaryText = "Line \(match.line)"
            content.secondaryTextProperties.color = .secondaryLabel
            cell.contentConfiguration = content
            cell.accessibilityLabel = "Line \(match.line): \(match.preview.trimmingCharacters(in: .whitespaces))"
        default:
            break
        }
        return cell
    }

    /// The matching line, trimmed, with its matches marked.
    static func preview(_ match: ContentMatch) -> NSAttributedString {
        let font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .monospacedSystemFont(ofSize: 14, weight: .regular))
        let (line, ranges) = FileBrowsing.preview(match)
        let text = NSMutableAttributedString(string: line, attributes: [.font: font])
        for range in ranges {
            text.addAttributes([.backgroundColor: TabTheme.accentSoft, .foregroundColor: UIColor.label], range: range)
        }
        return text
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch search.results {
        case .names(let paths):
            open(paths[indexPath.row], nil)
        case .contents(let found):
            let file = found.files[indexPath.section]
            open(file.path, Int(file.matches[indexPath.row].line))
        default:
            break
        }
    }
}
