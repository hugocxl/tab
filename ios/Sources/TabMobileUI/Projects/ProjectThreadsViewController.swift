import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A project's threads, as the desktop's Threads panel lists them: every thread
/// the coordinator or the person started, filtered by status and searched, each
/// with its agent, lane and what it is doing. Tapping one opens it beside the
/// coordinator; swipes and the context menu merge, stop, archive or delete it.
final class ProjectThreadsViewController: UITableViewController {
    private let server: ServerModel
    private let project: ProjectId
    private let onOpen: (ProjectThread) -> Void
    private let filterControl = UISegmentedControl()
    private var filter: ProjectThreadFilter = .all
    private var query = ""
    private var listed: [ProjectThread] = []
    /// What each listed row showed, so only a change reloads the table and an open swipe stays open.
    private var shown: [[String]] = []

    init(server: ServerModel, project: ProjectId, onOpen: @escaping (ProjectThread) -> Void) {
        self.server = server
        self.project = project
        self.onOpen = onOpen
        super.init(style: .plain)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Threads"
        navigationItem.largeTitleDisplayMode = .never
        tableView.register(ThreadCell.self, forCellReuseIdentifier: "thread")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
        tableView.keyboardDismissMode = .onDrag

        if navigationController?.viewControllers.first === self {
            navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
                self?.dismiss(animated: true)
            })
        }
        let add = UIBarButtonItem(title: "New Thread", image: AppIcon.conversationAdd.systemImage, primaryAction: UIAction { [weak self] _ in
            self?.showNewThread()
        })
        add.accessibilityLabel = "New Thread"
        navigationItem.rightBarButtonItem = add

        let search = UISearchController()
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = "Search threads"
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false

        for (index, filter) in ProjectThreadFilter.allCases.enumerated() {
            filterControl.insertSegment(action: UIAction(title: filter.title) { [weak self] _ in
                self?.filter = filter
                self?.setNeedsUpdateProperties()
            }, at: index, animated: false)
        }
        filterControl.selectedSegmentIndex = 0
        filterControl.accessibilityLabel = "Show"
        filterControl.translatesAutoresizingMaskIntoConstraints = false
        let header = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 52))
        header.addSubview(filterControl)
        NSLayoutConstraint.activate([
            filterControl.leadingAnchor.constraint(equalTo: header.layoutMarginsGuide.leadingAnchor),
            filterControl.trailingAnchor.constraint(equalTo: header.layoutMarginsGuide.trailingAnchor),
            filterControl.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            filterControl.heightAnchor.constraint(greaterThanOrEqualToConstant: 34),
        ])
        tableView.tableHeaderView = header

        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self] _ in self?.reload() }, for: .valueChanged)
        refreshControl = refresh
        server.refreshProject(project)
    }

    override func updateProperties() {
        super.updateProperties()
        navigationItem.subtitle = server.projects[project]?.name
        let threads = server.threads(of: project)
        listed = ProjectThreadPresentation.filter(threads, filter: filter, query: query)
        let next = listed.map(signature)
        if next != shown {
            shown = next
            tableView.reloadData()
        }
        if listed.isEmpty {
            if threads.isEmpty && query.isEmpty && filter == .all {
                var empty = UIContentUnavailableConfiguration.empty()
                empty.image = AppIcon.conversation.systemImage
                empty.text = "No Threads"
                empty.secondaryText = "Start one with New Thread, or ask the coordinator to work on something."
                contentUnavailableConfiguration = empty
            } else {
                contentUnavailableConfiguration = UIContentUnavailableConfiguration.search()
            }
        } else {
            contentUnavailableConfiguration = nil
        }
    }

    private func signature(_ thread: ProjectThread) -> [String] {
        [thread.id.description, ProjectThreadPresentation.title(thread), lane(thread) ?? "", ProjectThreadPresentation.detail(thread),
         "\(ProjectThreadPresentation.mark(thread))", "\(thread.provider)"]
    }

    private func lane(_ thread: ProjectThread) -> String? {
        ProjectThreadPresentation.lane(thread) { [server] in server.repositoryName($0) }
    }

    /// Reads the threads again for pull to refresh, ending the spinner once answered.
    private func reload() {
        Task {
            _ = try? await server.projectRequest(.listThreads(project: project))
            refreshControl?.endRefreshing()
        }
    }

    // MARK: Table

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { listed.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "thread", for: indexPath)
        if let cell = cell as? ThreadCell, listed.indices.contains(indexPath.row) {
            let thread = listed[indexPath.row]
            cell.configure(thread, lane: lane(thread))
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard listed.indices.contains(indexPath.row) else { return }
        open(listed[indexPath.row])
    }

    override func tableView(_ tableView: UITableView,
                            trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard listed.indices.contains(indexPath.row) else { return nil }
        let thread = listed[indexPath.row]
        var actions: [UIContextualAction] = []
        if thread.phase == .queued {
            let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
                self?.delete(thread)
                done(false)
            }
            delete.image = AppIcon.trash.systemImage
            actions.append(delete)
        } else if ProjectThreadPresentation.running(thread) {
            let stop = UIContextualAction(style: .normal, title: "Stop") { [weak self] _, _, done in
                self?.stop(thread)
                done(true)
            }
            stop.image = UIImage(systemName: "stop.circle")
            stop.backgroundColor = TabTheme.warning
            actions.append(stop)
        } else {
            let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
                self?.delete(thread)
                done(false)
            }
            delete.image = AppIcon.trash.systemImage
            let archive = UIContextualAction(style: .normal, title: thread.archived ? "Unarchive" : "Archive") { [weak self] _, _, done in
                self?.setArchived(thread, archived: !thread.archived)
                done(true)
            }
            archive.image = UIImage(systemName: thread.archived ? "tray.and.arrow.up" : "archivebox")
            archive.backgroundColor = .systemIndigo
            actions += [delete, archive]
        }
        return UISwipeActionsConfiguration(actions: actions)
    }

    override func tableView(_ tableView: UITableView,
                            leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard listed.indices.contains(indexPath.row) else { return nil }
        let thread = listed[indexPath.row]
        guard ProjectThreadPresentation.mergeable(thread) else { return nil }
        let merge = UIContextualAction(style: .normal, title: "Merge") { [weak self] _, _, done in
            self?.merge(thread, clean: false)
            done(true)
        }
        merge.image = AppIcon.gitBranch.systemImage
        merge.backgroundColor = TabTheme.success
        return UISwipeActionsConfiguration(actions: [merge])
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                            point: CGPoint) -> UIContextMenuConfiguration? {
        guard listed.indices.contains(indexPath.row) else { return nil }
        let thread = listed[indexPath.row]
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in self?.actions(for: thread) })
    }

    // MARK: Actions

    /// Everything a thread offers, by the desktop's rules: lanes merge and clean
    /// only while the agent rests, a running thread stops, a resting one archives or deletes.
    func actions(for thread: ProjectThread) -> UIMenu {
        // Its conversation doesn't exist yet.
        if thread.phase == .queued {
            return UIMenu(title: ProjectThreadPresentation.title(thread), children: [
                UIAction(title: "Start Now", image: UIImage(systemName: "play.circle")) { [weak self] _ in self?.startNow(thread) },
                UIAction(title: "Delete Thread", image: AppIcon.trash.systemImage, attributes: .destructive) { [weak self] _ in
                    self?.delete(thread)
                },
            ])
        }
        var children: [UIMenuElement] = [
            UIAction(title: "Open Thread", image: AppIcon.conversation.systemImage) { [weak self] _ in self?.open(thread) },
        ]
        if !thread.lanes.isEmpty {
            children.append(UIAction(title: "Review Lane", image: AppIcon.diff.systemImage) { [weak self] _ in
                self?.reviewLane(thread)
            })
            var lane: [UIMenuElement] = []
            if ProjectThreadPresentation.mergeable(thread) {
                lane.append(UIAction(title: "Merge Lane", image: AppIcon.gitBranch.systemImage) { [weak self] _ in
                    self?.merge(thread, clean: false)
                })
                lane.append(UIAction(title: "Merge and Remove Worktrees", image: AppIcon.gitGraph.systemImage) { [weak self] _ in
                    self?.merge(thread, clean: true)
                })
            }
            if ProjectThreadPresentation.cleanable(thread) {
                lane.append(UIAction(title: "Remove Worktrees…", image: UIImage(systemName: "folder.badge.minus"),
                                     attributes: .destructive) { [weak self] _ in self?.clean(thread) })
            }
            if !lane.isEmpty { children.append(UIMenu(options: .displayInline, children: lane)) }
        }
        if ProjectThreadPresentation.running(thread) {
            children.append(UIAction(title: "Stop Thread", image: UIImage(systemName: "stop.circle")) { [weak self] _ in
                self?.stop(thread)
            })
        } else {
            let archive = UIAction(title: thread.archived ? "Unarchive Thread" : "Archive Thread",
                                   image: UIImage(systemName: thread.archived ? "tray.and.arrow.up" : "archivebox")) { [weak self] _ in
                self?.setArchived(thread, archived: !thread.archived)
            }
            let delete = UIAction(title: "Delete Thread", image: AppIcon.trash.systemImage, attributes: .destructive) { [weak self] _ in
                self?.delete(thread)
            }
            children.append(UIMenu(options: .displayInline, children: [archive, delete]))
        }
        return UIMenu(title: ProjectThreadPresentation.title(thread), children: children)
    }

    private func startNow(_ thread: ProjectThread) {
        Task {
            do { try await server.projectRequest(.startThread(project: project, thread: thread.id)) } catch {
                showProjectError("Couldn't Start the Thread", error)
            }
        }
    }

    private func open(_ thread: ProjectThread) {
        guard thread.phase != .queued else { return }
        let onOpen = onOpen
        dismiss(animated: true)
        onOpen(thread)
    }

    private func reviewLane(_ thread: ProjectThread) {
        navigationController?.pushViewController(LaneReviewViewController(server: server, project: project, thread: thread),
                                                 animated: true)
    }

    private func showNewThread() {
        let controller = NewThreadViewController(server: server, project: project) { [weak self] snapshot in
            guard let self else { return }
            let thread = server.threads(of: project).first { $0.id == snapshot.session }
                ?? ProjectThread(id: snapshot.session, title: "New thread", provider: snapshot.provider,
                                 providerID: snapshot.providerID, model: snapshot.model, status: snapshot.status)
            open(thread)
        }
        navigationController?.pushViewController(controller, animated: true)
    }

    private func merge(_ thread: ProjectThread, clean: Bool) {
        Task {
            do {
                let reply = try await server.projectRequest(.mergeThread(project: project, thread: thread.id, clean: clean))
                guard case .merged(let outcomes, _) = reply else { return }
                let summary = ProjectThreadPresentation.mergeSummary(outcomes)
                showProjectMessage(summary.failed ? "Nothing Merged" : "Lane Merged", summary.text)
            } catch {
                showProjectError("Couldn't Merge the Lane", error)
            }
        }
    }

    private func clean(_ thread: ProjectThread) {
        let owned = thread.lanes.filter(\.owned).map(\.directory).joined(separator: ", ")
        confirmProjectAction("Remove the worktrees of “\(ProjectThreadPresentation.title(thread))”?",
                             message: "Removes \(owned) and archives the thread. Branches whose work is merged are deleted with them.",
                             confirm: "Remove") { [weak self] in
            self?.cleanRequest(thread, force: false)
        }
    }

    private func cleanRequest(_ thread: ProjectThread, force: Bool) {
        Task {
            do {
                try await server.projectRequest(.cleanThread(project: project, thread: thread.id, force: force))
            } catch where !force {
                confirmProjectAction("Remove Them Anyway?",
                                     message: "\(ProjectFormat.message(error)) Uncommitted changes are lost; unmerged branches are kept.",
                                     confirm: "Remove Anyway") {
                    self.cleanRequest(thread, force: true)
                }
            } catch {
                showProjectError("Couldn't Remove the Worktrees", error)
            }
        }
    }

    private func stop(_ thread: ProjectThread) {
        Task {
            do {
                try await server.stopThread(thread.id, in: project)
            } catch {
                showProjectError("Couldn't Stop the Thread", error)
            }
        }
    }

    private func setArchived(_ thread: ProjectThread, archived: Bool) {
        Task {
            do {
                try await server.projectRequest(.archiveThread(project: project, thread: thread.id, archived: archived))
            } catch {
                showProjectError("Couldn't Update the Thread", error)
            }
        }
    }

    private func delete(_ thread: ProjectThread) {
        let worktrees = thread.lanes.contains(where: \.owned) ? " The worktrees the project made for it are removed too." : ""
        confirmProjectAction("Delete “\(ProjectThreadPresentation.title(thread))”?",
                             message: thread.phase == .queued ? "It never starts." : "Its conversation is removed for good.\(worktrees)", confirm: "Delete") { [weak self] in
            self?.deleteRequest(thread, force: false)
        }
    }

    private func deleteRequest(_ thread: ProjectThread, force: Bool) {
        Task {
            do {
                try await server.projectRequest(.deleteThread(project: project, thread: thread.id, force: force))
            } catch where !force {
                confirmProjectAction("Delete Anyway?",
                                     message: "\(ProjectFormat.message(error)) Uncommitted changes in its worktrees are lost.",
                                     confirm: "Delete Anyway") {
                    self.deleteRequest(thread, force: true)
                }
            } catch {
                showProjectError("Couldn't Delete the Thread", error)
            }
        }
    }
}

extension ProjectThreadsViewController: UISearchResultsUpdating {
    func updateSearchResults(for searchController: UISearchController) {
        query = searchController.searchBar.text ?? ""
        setNeedsUpdateProperties()
    }
}

/// One thread: its agent's logo, its title over its lane and detail, and its status mark.
private final class ThreadCell: UITableViewCell {
    private let logo = UIImageView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let mark = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        logo.contentMode = .scaleAspectFit
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 2
        detailLabel.font = .preferredFont(forTextStyle: .subheadline)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 2
        mark.contentMode = .scaleAspectFit
        mark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        spinner.hidesWhenStopped = true
        let text = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        text.axis = .vertical
        text.spacing = 2
        for view in [logo, text, mark, spinner] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        let side = UIFontMetrics(forTextStyle: .body).scaledValue(for: 20)
        NSLayoutConstraint.activate([
            logo.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            logo.widthAnchor.constraint(equalToConstant: side),
            logo.heightAnchor.constraint(equalToConstant: side),
            logo.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            text.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: 12),
            text.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            text.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            text.trailingAnchor.constraint(equalTo: mark.leadingAnchor, constant: -8),
            mark.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            mark.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: 22),
            spinner.centerXAnchor.constraint(equalTo: mark.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: mark.centerYAnchor),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ thread: ProjectThread, lane: String?) {
        let side = UIFontMetrics(forTextStyle: .body).scaledValue(for: 20)
        logo.image = AgentLogo.image(thread.provider, side: side)
        titleLabel.text = ProjectThreadPresentation.title(thread)
        let detail = ProjectThreadPresentation.detail(thread)
        detailLabel.text = lane.map { "\($0) · \(detail)" } ?? detail
        let state = ProjectThreadPresentation.mark(thread)
        var markLabel: String?
        mark.isHidden = false
        spinner.stopAnimating()
        switch state {
        case .none:
            mark.image = nil
        case .working:
            mark.image = nil
            spinner.startAnimating()
            markLabel = "Working"
        case .attention:
            mark.image = UIImage(systemName: "exclamationmark.circle.fill")
            mark.tintColor = TabTheme.warning
            markLabel = "Needs you"
        case .failed:
            mark.image = UIImage(systemName: "xmark.octagon.fill")
            mark.tintColor = TabTheme.danger
            markLabel = "Failed"
        case .done:
            mark.image = UIImage(systemName: "checkmark.circle")
            mark.tintColor = TabTheme.success
            markLabel = "Done"
        }
        accessibilityLabel = [titleLabel.text, lane, detail, markLabel, thread.archived ? "Archived" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }
}
