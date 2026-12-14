import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// Browses the Mac's folders to add one as a repository, as the Mac's remote
/// folder browser does: each folder lists the ones inside it, and Add takes
/// the folder shown.
final class FolderBrowserViewController: UICollectionViewController {
    private let server: ServerModel
    private let path: ServerPath
    private var folders: [ServerPath] = []
    private var failure: String?
    private var loading = true
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private let statusView = UIContentUnavailableView(configuration: .loading())
    /// Called with the added repository, after the sheet closes.
    var onAdded: ((RepositoryId) -> Void)?

    /// Opens the browser in the Mac's home folder, with the folders above it
    /// to go back to.
    static func present(over presenter: UIViewController, server: ServerModel, onAdded: @escaping (RepositoryId) -> Void) {
        guard let home = server.home.flatMap(server.repository)?.directory else { return }
        var paths = [home]
        while let parent = ServerModel.parentFolder(of: paths[0]) { paths.insert(parent, at: 0) }
        let controllers = paths.map { path in
            let browser = FolderBrowserViewController(server: server, path: path)
            browser.onAdded = onAdded
            return browser
        }
        let navigation = UINavigationController()
        navigation.setViewControllers(controllers, animated: false)
        navigation.modalPresentationStyle = .formSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        presenter.present(navigation, animated: true)
    }

    init(server: ServerModel, path: ServerPath) {
        self.server = server
        self.path = path
        var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        configuration.backgroundColor = .clear
        configuration.headerMode = .supplementary
        super.init(collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = path.rawValue == "/" ? "/" : path.lastComponent
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .clear
        collectionView.backgroundColor = .clear
        collectionView.topEdgeEffect.style = .soft
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        let add = UIBarButtonItem(title: "Add", style: .prominent, target: self, action: #selector(add))
        add.accessibilityHint = "Adds \(path.rawValue) as a repository"
        navigationItem.rightBarButtonItem = add

        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, String> { cell, _, folder in
            var content = UIListContentConfiguration.cell()
            content.image = FileIcon.image(for: folder, isDirectory: true, side: UIFontMetrics(forTextStyle: .body).scaledValue(for: 22))
            content.text = ServerPath(folder).lastComponent
            cell.contentConfiguration = content
            cell.accessories = [.disclosureIndicator()]
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader) { [weak self] header, _, _ in
            var content = UIListContentConfiguration.header()
            content.text = self.map { ServerModel.abbreviate($0.path) }
            header.contentConfiguration = content
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { view, path, folder in
            view.dequeueConfiguredReusableCell(using: cell, for: path, item: folder)
        }
        dataSource.supplementaryViewProvider = { view, _, path in
            view.dequeueConfiguredReusableSupplementary(using: header, for: path)
        }
        statusView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusView)
        NSLayoutConstraint.activate([
            statusView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            statusView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])
        load()
    }

    private func load() {
        Task {
            do {
                folders = try await server.listFolders(path)
                    .filter { !$0.lastComponent.hasPrefix(".") }
                    .sorted { $0.lastComponent.localizedStandardCompare($1.lastComponent) == .orderedAscending }
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            loading = false
            show()
        }
    }

    private func show() {
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(folders.map(\.rawValue))
        dataSource.apply(snapshot, animatingDifferences: false)
        var configuration: UIContentUnavailableConfiguration?
        if let failure {
            var value = UIContentUnavailableConfiguration.empty()
            value.image = UIImage(systemName: "exclamationmark.triangle")
            value.text = "Couldn't List Folders"
            value.secondaryText = failure
            configuration = value
        } else if loading {
            configuration = .loading()
        }
        statusView.configuration = configuration ?? .empty()
        statusView.isHidden = configuration == nil
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let folder = dataSource.itemIdentifier(for: indexPath) else { return }
        let next = FolderBrowserViewController(server: server, path: ServerPath(folder))
        next.onAdded = onAdded
        navigationController?.pushViewController(next, animated: true)
    }

    @objc private func add() {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        let button = navigationItem.rightBarButtonItem
        navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
        isModalInPresentation = true
        Task {
            do {
                let repository = try await server.addRepository(path)
                let onAdded = onAdded
                dismiss(animated: true) { onAdded?(repository) }
            } catch {
                navigationItem.rightBarButtonItem = button
                isModalInPresentation = false
                let alert = UIAlertController(title: "Couldn't Add the Repository", message: error.localizedDescription,
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                present(alert, animated: true)
            }
        }
    }
}

/// A repository's terminals that still run but no tab shows, as the Mac's
/// sidebar lists them, to show one again in a pane.
final class DetachedTerminalsViewController: UICollectionViewController {
    private let server: ServerModel
    private let repository: RepositoryDescriptor
    private var sessions: [RepositorySession] = []
    private var failure: String?
    private var loading = true
    private var dataSource: UICollectionViewDiffableDataSource<Int, SessionId>!
    private let statusView = UIContentUnavailableView(configuration: .loading())
    /// Called with the tab and pane that show the terminal again, after the sheet closes.
    var onOpened: ((TabId, PaneId?) -> Void)?

    static func present(over presenter: UIViewController, server: ServerModel, repository: RepositoryDescriptor,
                        onOpened: @escaping (TabId, PaneId?) -> Void) {
        let controller = DetachedTerminalsViewController(server: server, repository: repository)
        controller.onOpened = onOpened
        let navigation = UINavigationController(rootViewController: controller)
        navigation.modalPresentationStyle = .formSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        presenter.present(navigation, animated: true)
    }

    private init(server: ServerModel, repository: RepositoryDescriptor) {
        self.server = server
        self.repository = repository
        var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        configuration.backgroundColor = .clear
        configuration.footerMode = .supplementary
        super.init(collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Detached Terminals"
        navigationItem.subtitle = repository.home ? "Home" : repository.name
        view.backgroundColor = .clear
        collectionView.backgroundColor = .clear
        collectionView.topEdgeEffect.style = .soft
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, SessionId> { [weak self] cell, _, id in
            guard let session = self?.sessions.first(where: { $0.info.id == id }) else { return }
            var content = UIListContentConfiguration.subtitleCell()
            content.image = PaneKind.terminal.symbol.systemImage
            content.text = ServerModel.abbreviate(session.info.directory)
            content.secondaryText = session.status == .starting ? "Starting" : "Running"
            content.secondaryTextProperties.color = .secondaryLabel
            cell.contentConfiguration = content
            cell.accessories = [.disclosureIndicator()]
        }
        let footer = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter) { footer, _, _ in
            var content = UIListContentConfiguration.footer()
            content.text = "These terminals still run on the Mac, but no pane shows them. Choose one to show it in a pane again."
            footer.contentConfiguration = content
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { view, path, id in
            view.dequeueConfiguredReusableCell(using: cell, for: path, item: id)
        }
        dataSource.supplementaryViewProvider = { view, _, path in
            view.dequeueConfiguredReusableSupplementary(using: footer, for: path)
        }
        statusView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusView)
        NSLayoutConstraint.activate([
            statusView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            statusView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])
        Task {
            do {
                sessions = try await server.detachedTerminals(in: repository.id)
            } catch {
                failure = error.localizedDescription
            }
            loading = false
            show()
        }
    }

    private func show() {
        var snapshot = NSDiffableDataSourceSnapshot<Int, SessionId>()
        snapshot.appendSections([0])
        snapshot.appendItems(sessions.map(\.info.id))
        dataSource.apply(snapshot, animatingDifferences: false)
        var configuration: UIContentUnavailableConfiguration?
        if let failure {
            var value = UIContentUnavailableConfiguration.empty()
            value.image = UIImage(systemName: "exclamationmark.triangle")
            value.text = "Couldn't List Terminals"
            value.secondaryText = failure
            configuration = value
        } else if loading {
            configuration = .loading()
        } else if sessions.isEmpty {
            var value = UIContentUnavailableConfiguration.empty()
            value.image = PaneKind.terminal.symbol.systemImage
            value.text = "No Detached Terminals"
            value.secondaryText = "Every terminal of \(repository.home ? "Home" : repository.name) is in a tab."
            configuration = value
        }
        statusView.configuration = configuration ?? .empty()
        statusView.isHidden = configuration == nil
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        do {
            let tab = try server.reattach(id, in: repository.id)
            let pane = server.tab(tab)?.tab.panes.first { $0.content.session == id }?.id
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            let onOpened = onOpened
            dismiss(animated: true) { onOpened?(tab, pane) }
        } catch {
            let alert = UIAlertController(title: "Couldn't Show the Terminal", message: error.localizedDescription,
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
        }
    }
}
