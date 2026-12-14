import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A Mac's editor pane, read-only: the file as it is on the Mac, colored by
/// its language, with line numbers. Editing stays on the Mac, where the pane
/// keeps its unsaved changes. Pull down to read it again.
final class EditorPaneViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    let server: ServerModel
    let repository: RepositoryId
    let path: String
    private let table = UITableView(frame: .zero, style: .plain)
    private var text = ""
    /// The highlighted file, cut into lines.
    private var lines: [NSAttributedString] = []
    private var loading: Task<Void, Never>?

    init(server: ServerModel, repository: RepositoryId, path: String) {
        self.server = server
        self.repository = repository
        self.path = path
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit { loading?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        table.dataSource = self
        table.delegate = self
        table.separatorStyle = .none
        table.allowsSelection = false
        table.register(CodeLineCell.self, forCellReuseIdentifier: CodeLineCell.reuseIdentifier)
        table.translatesAutoresizingMaskIntoConstraints = false
        table.refreshControl = UIRefreshControl(frame: .zero, primaryAction: UIAction { [weak self] _ in self?.load() })
        table.accessibilityLabel = (path as NSString).lastPathComponent
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.topAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.highlight()
        }
        load()
    }

    override func contentScrollView(for edge: NSDirectionalRectEdge) -> UIScrollView? { table }

    private func load() {
        if lines.isEmpty {
            var configuration = UIContentUnavailableConfiguration.loading()
            configuration.text = "Loading \((path as NSString).lastPathComponent)"
            contentUnavailableConfiguration = configuration
        }
        loading?.cancel()
        loading = Task { [weak self] in
            guard let self else { return }
            do {
                let content = try await server.readText(path, in: repository)
                guard !Task.isCancelled else { return }
                table.refreshControl?.endRefreshing()
                text = content.content
                contentUnavailableConfiguration = nil
                highlight()
            } catch {
                guard !Task.isCancelled else { return }
                table.refreshControl?.endRefreshing()
                var failed = UIContentUnavailableConfiguration.empty()
                failed.image = AppIcon.circleAlert.systemImage
                failed.text = "Couldn't Open \((path as NSString).lastPathComponent)"
                failed.secondaryText = error.localizedDescription
                failed.button = .plain()
                failed.button.title = "Try Again"
                failed.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.load() }
                contentUnavailableConfiguration = failed
            }
        }
    }

    /// Colors the whole file once, so a comment or string that spans lines
    /// keeps its color, then cuts it into lines for the table.
    private func highlight() {
        let colored = CodeBlockView.highlighted(text, language: PaneViewers.language(forPath: path), textStyle: .body)
        let source = colored.string as NSString
        var lines: [NSAttributedString] = []
        var start = 0
        while start <= source.length {
            let end = source.range(of: "\n", range: NSRange(location: start, length: source.length - start)).location
            let stop = end == NSNotFound ? source.length : end
            lines.append(colored.attributedSubstring(from: NSRange(location: start, length: stop - start)))
            if end == NSNotFound { break }
            start = stop + 1
        }
        // A file's last newline doesn't start another line.
        if lines.count > 1, lines.last?.length == 0 { lines.removeLast() }
        self.lines = lines
        table.reloadData()
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { lines.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: CodeLineCell.reuseIdentifier, for: indexPath)
        guard let cell = cell as? CodeLineCell else { return cell }
        let line = lines[indexPath.row]
        cell.configure(number: String(indexPath.row + 1), text: line, digits: String(lines.count).count, font: CodeLineCell.font)
        cell.accessibilityLabel = "Line \(indexPath.row + 1), \(line.string)"
        return cell
    }

    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                   point: CGPoint) -> UIContextMenuConfiguration? {
        let line = lines[indexPath.row].string
        let text = text
        return UIContextMenuConfiguration(actionProvider: { _ in
            UIMenu(children: [
                UIAction(title: "Copy Line", image: AppIcon.copy.systemImage) { _ in UIPasteboard.general.string = line },
                UIAction(title: "Copy File", image: AppIcon.copy.systemImage) { _ in UIPasteboard.general.string = text },
            ])
        })
    }
}
