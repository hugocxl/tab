import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A repository's files, as the Mac's Files panel: one folder at a time,
/// folders first, with file-type icons. Searching finds files by name or by
/// content; a content match opens its file at the line.
final class FileBrowserViewController: UITableViewController, UISearchResultsUpdating, UISearchBarDelegate {
    private let folder: FolderController
    private let search: FileSearchController
    private lazy var results = FileSearchResultsViewController(search: search) { [weak self] path, line in
        self?.openFile(path, line: line)
    }

    /// The repository's top folder.
    convenience init(server: ServerModel, repository: RepositoryId) {
        self.init(server: server, repository: repository, path: "",
                  search: FileSearchController(server: server, repository: repository))
    }

    init(server: ServerModel, repository: RepositoryId, path: String, search: FileSearchController) {
        folder = FolderController(server: server, repository: repository, path: path)
        self.search = search
        super.init(style: .plain)
        title = path.isEmpty ? server.repository(repository)?.name ?? "Files" : (path as NSString).lastPathComponent
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// This browser in a navigation controller, as a resizable sheet.
    func inSheet() -> UINavigationController {
        let navigation = UINavigationController(rootViewController: self)
        navigation.modalPresentationStyle = .pageSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.selectedDetentIdentifier = .large
            sheet.prefersGrabberVisible = true
        }
        return navigation
    }

    private var server: ServerModel { folder.server }
    private var repository: RepositoryId { folder.repository }

    override func viewDidLoad() {
        super.viewDidLoad()
        if navigationController?.viewControllers.first === self {
            navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
                self?.dismiss(animated: true)
            })
        }
        navigationItem.subtitle = folder.path.isEmpty ? "Files" : folder.path
        if folder.path.isEmpty {
            let controller = UISearchController(searchResultsController: results)
            controller.searchResultsUpdater = self
            controller.searchBar.placeholder = "Search Files"
            controller.searchBar.scopeButtonTitles = FileSearchController.Mode.allCases.map(\.title)
            controller.searchBar.delegate = self
            controller.searchBar.autocapitalizationType = .none
            controller.searchBar.autocorrectionType = .no
            controller.showsSearchResultsController = true
            navigationItem.searchController = controller
            navigationItem.preferredSearchBarPlacement = .stacked
            navigationItem.hidesSearchBarWhenScrolling = false
            definesPresentationContext = true
        }
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "entry")
        refreshControl = UIRefreshControl(frame: .zero, primaryAction: UIAction { [weak self] _ in self?.reload() })
        reload()
    }

    private func reload() {
        Task { [weak self] in
            await self?.folder.load()
            self?.refreshControl?.endRefreshing()
        }
    }

    override func updateProperties() {
        super.updateProperties()
        switch folder.phase {
        case .loading:
            var loading = UIContentUnavailableConfiguration.loading()
            loading.text = "Loading Files"
            contentUnavailableConfiguration = loading
        case .failed(let message):
            var failed = UIContentUnavailableConfiguration.empty()
            failed.image = AppIcon.triangleAlert.systemImage
            failed.text = "Couldn't List This Folder"
            failed.secondaryText = message
            var retry = UIButton.Configuration.borderedProminent()
            retry.title = "Try Again"
            failed.button = retry
            failed.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.reload() }
            contentUnavailableConfiguration = failed
        case .loaded(let entries):
            if entries.isEmpty {
                var empty = UIContentUnavailableConfiguration.empty()
                empty.image = AppIcon.folder.systemImage
                empty.text = "Empty Folder"
                contentUnavailableConfiguration = empty
            } else {
                contentUnavailableConfiguration = nil
            }
        }
        tableView.reloadData()
    }

    private var entries: [FileEntry] {
        if case .loaded(let entries) = folder.phase { return entries }
        return []
    }

    // MARK: Search

    func updateSearchResults(for searchController: UISearchController) {
        let mode = FileSearchController.Mode(rawValue: searchController.searchBar.selectedScopeButtonIndex) ?? .names
        results.mode = mode
        search.search(searchController.searchBar.text ?? "", mode: mode)
    }

    func searchBar(_ searchBar: UISearchBar, selectedScopeButtonIndexDidChange selectedScope: Int) {
        guard let controller = navigationItem.searchController else { return }
        updateSearchResults(for: controller)
    }

    // MARK: Table

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { entries.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "entry", for: indexPath)
        let entry = entries[indexPath.row]
        var content = UIListContentConfiguration.cell()
        content.text = entry.name.rawValue
        content.textProperties.color = entry.isIgnored ? .secondaryLabel : .label
        content.image = FileIcon.image(for: entry.path.rawValue, isDirectory: entry.isDirectory, side: 22, artwork: .duotone)
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.accessibilityLabel = entry.name.rawValue + (entry.isDirectory ? ", folder" : "")
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let entry = entries[indexPath.row]
        let path = FileBrowsing.join(folder.path, entry.name.rawValue)
        if entry.isDirectory {
            let next = FileBrowserViewController(server: server, repository: repository, path: path, search: search)
            navigationController?.pushViewController(next, animated: true)
        } else {
            openFile(path, line: nil)
        }
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                            point: CGPoint) -> UIContextMenuConfiguration? {
        let entry = entries[indexPath.row]
        let path = FileBrowsing.join(folder.path, entry.name.rawValue)
        let cell = tableView.cellForRow(at: indexPath)
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            guard let self else { return nil }
            var actions = FileActions.copyActions(server: server, repository: repository, path: path)
            if !entry.isDirectory {
                actions.append(UIAction(title: "Share…", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                    guard let self else { return }
                    FileActions.share(server: server, repository: repository, path: path, from: self, source: cell)
                })
            }
            return UIMenu(children: actions)
        })
    }

    private func openFile(_ path: String, line: Int?) {
        let viewer = FileViewerViewController(server: server, repository: repository, path: path, line: line)
        navigationController?.pushViewController(viewer, animated: true)
    }
}

/// What the file screens offer for a file: copying its path, sharing its bytes.
@MainActor
enum FileActions {
    static func copyActions(server: ServerModel, repository: RepositoryId, path: String) -> [UIAction] {
        var actions = [UIAction(title: "Copy Relative Path", image: AppIcon.copy.systemImage) { _ in
            UIPasteboard.general.string = path
        }]
        if let absolute = server.absolutePath(path, in: repository) {
            actions.append(UIAction(title: "Copy Path", image: AppIcon.copy.systemImage) { _ in UIPasteboard.general.string = absolute })
        }
        return actions
    }

    /// Reads the file from the Mac and offers it to the share sheet as a file of the same name.
    static func share(server: ServerModel, repository: RepositoryId, path: String, from presenter: UIViewController,
                      source: UIView?, barButton: UIBarButtonItem? = nil) {
        Task { @MainActor in
            do {
                guard case .bytes(let file) = try await server.files(repository, .readBytes(ServerPath(path))) else {
                    throw ConnectError.failed("The Mac gave an unexpected reply.")
                }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent((path as NSString).lastPathComponent)
                try file.bytes.write(to: url)
                let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                activity.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: folder) }
                activity.popoverPresentationController?.sourceView = source ?? presenter.view
                if let barButton { activity.popoverPresentationController?.barButtonItem = barButton }
                presenter.present(activity, animated: true)
            } catch {
                let alert = UIAlertController(title: "Couldn't Share the File", message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                presenter.present(alert, animated: true)
            }
        }
    }
}
