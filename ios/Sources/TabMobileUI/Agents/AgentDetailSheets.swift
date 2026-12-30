import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// Text to read, select and copy in a sheet, such as a tool's whole output or a reply.
/// It can load the text first, from the Mac.
final class AgentTextViewerController: UIViewController {
    private let text = UITextView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let monospaced: Bool
    private let load: () async throws -> String

    init(title: String, monospaced: Bool, load: @escaping () async throws -> String) {
        self.monospaced = monospaced
        self.load = load
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    convenience init(title: String, text: String, monospaced: Bool = false) {
        self.init(title: title, monospaced: monospaced) { text }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func inSheet() -> UINavigationController {
        let navigation = UINavigationController(rootViewController: self)
        navigation.modalPresentationStyle = .pageSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        return navigation
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        let copy = UIBarButtonItem(title: "Copy", image: AppIcon.copy.systemImage, primaryAction: UIAction { [weak self] _ in
            UIPasteboard.general.string = self?.text.text
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        })
        copy.accessibilityLabel = "Copy"
        copy.isEnabled = false
        navigationItem.rightBarButtonItem = copy
        text.isEditable = false
        text.alwaysBounceVertical = true
        text.adjustsFontForContentSizeCategory = true
        text.font = monospaced
            ? UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
            : .preferredFont(forTextStyle: .body)
        text.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 24, right: 12)
        text.translatesAutoresizingMaskIntoConstraints = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.hidesWhenStopped = true
        view.addSubview(text)
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: view.topAnchor),
            text.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            text.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor),
            text.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor),
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
        ])
        spinner.startAnimating()
        Task { [weak self] in
            guard let self else { return }
            defer { spinner.stopAnimating() }
            do {
                text.text = try await load()
                copy.isEnabled = true
            } catch {
                var empty = UIContentUnavailableConfiguration.empty()
                empty.text = "Couldn't Load"
                empty.secondaryText = error.localizedDescription
                contentUnavailableConfiguration = empty
            }
        }
    }
}

/// The steps of an agent the conversation's agent started: its tool calls and what it
/// wrote, newest last, read again as it works. Older saved steps load on request, and
/// Stop ends it while it runs.
final class AgentSubagentStepsController: UITableViewController {
    private let controller: AgentChatController
    private let toolUseID: String
    private let taskID: String
    private var steps: [AgentChatItem] = []
    private var earlier = 0
    private var cursor: Int?
    private var unavailable = false
    private var loadedRevision: UInt64?
    private var loading = false

    init(controller: AgentChatController, subagent: AgentSubagent) {
        self.controller = controller
        toolUseID = subagent.toolUseID ?? ""
        taskID = subagent.id
        super.init(style: .insetGrouped)
        title = subagent.description
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func inSheet() -> UINavigationController {
        let navigation = UINavigationController(rootViewController: self)
        navigation.modalPresentationStyle = .pageSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        return navigation
    }

    private var subagent: AgentSubagent? { controller.snapshot?.subagents?.first { $0.id == taskID } }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "step")
    }

    /// Reads the steps again whenever the agent's steps change.
    override func updateProperties() {
        super.updateProperties()
        let agent = subagent
        let running = agent?.status == .running && agent?.stopRequested != true
        if running {
            let stop = UIBarButtonItem(title: "Stop", primaryAction: UIAction { [weak self] _ in self?.stop() })
            stop.tintColor = .systemRed
            navigationItem.rightBarButtonItem = stop
        } else {
            navigationItem.rightBarButtonItem = nil
        }
        let revision = agent?.stepsRevision ?? agent.flatMap { $0.steps.map(UInt64.init) } ?? 0
        guard revision != loadedRevision || steps.isEmpty && !unavailable else { return }
        loadedRevision = revision
        reload()
    }

    private func reload() {
        guard !toolUseID.isEmpty else {
            unavailable = true
            showEmpty()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let read = try await controller.subagentSteps(toolUseID)
                // Older steps already loaded stay above the newest.
                let ids = Set(read.items.map(\.id))
                let keepsOlder = cursor != nil
                steps = steps.filter { keepsOlder && !ids.contains($0.id) } + read.items
                earlier = cursor ?? read.earlierSteps ?? 0
                unavailable = read.unavailable == true
            } catch {
                unavailable = steps.isEmpty
            }
            tableView.reloadData()
            showEmpty()
        }
    }

    private func loadEarlier() {
        guard !loading, earlier > 0 else { return }
        loading = true
        Task { [weak self] in
            guard let self else { return }
            defer { loading = false }
            guard let page = try? await controller.subagentEarlier(toolUseID, before: cursor) else { return }
            let held = Set(steps.map(\.id))
            steps = page.items.filter { !held.contains($0.id) } + steps
            cursor = page.start
            earlier = page.start
            tableView.reloadData()
        }
    }

    private func stop() {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await controller.stopTask(taskID)
            } catch {
                let alert = UIAlertController(title: "Couldn't Stop", message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                present(alert, animated: true)
            }
        }
    }

    private func showEmpty() {
        guard steps.isEmpty else {
            contentUnavailableConfiguration = nil
            return
        }
        var empty = UIContentUnavailableConfiguration.empty()
        empty.text = unavailable ? "No Steps Saved" : "No Steps Yet"
        empty.secondaryText = unavailable ? "The Mac kept no steps for this agent." : nil
        contentUnavailableConfiguration = empty
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? (earlier > 0 ? 1 : 0) : steps.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "step", for: indexPath)
        var content = UIListContentConfiguration.subtitleCell()
        if indexPath.section == 0 {
            content.text = loading ? "Loading…" : "Load Earlier Steps"
            content.secondaryText = earlier == 1 ? "1 older step" : "\(earlier) older steps"
            content.textProperties.color = .tintColor
            content.image = AppIcon.history.systemImage
        } else {
            let item = steps[indexPath.row]
            switch item.kind {
            case .tool:
                let step = ToolStep(item)
                content.text = [step.verb, step.subject].filter { !$0.isEmpty }.joined(separator: " ")
                content.image = ToolCell.icon(item.tool?.category).systemImage
                content.secondaryText = item.tool?.status == .failed ? "Failed" : nil
            default:
                content.text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                content.textProperties.numberOfLines = 6
                content.image = item.kind == .user ? AppIcon.circleUser.systemImage : AppIcon.sparkles.systemImage
            }
            content.imageProperties.tintColor = .secondaryLabel
            content.secondaryTextProperties.color = .systemRed
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 0 {
            loadEarlier()
            return
        }
        let item = steps[indexPath.row]
        let body = item.kind == .tool ? (item.tool?.output ?? item.detail ?? item.tool?.input ?? "") : item.text
        guard !body.isEmpty else { return }
        navigationController?.pushViewController(AgentTextViewerController(title: ToolStep(item).verb, text: body,
                                                                           monospaced: item.kind == .tool), animated: true)
    }
}

/// Find in Conversation: what's shown is searched as you type, and the messages a long
/// conversation no longer holds on request. Choosing a match shows it.
final class AgentFindController: UITableViewController, UISearchResultsUpdating, UISearchBarDelegate {
    private struct Match: Hashable {
        var id: String
        var text: String
        var detail: String
        var archived: Bool
    }

    private let controller: AgentChatController
    private let onReveal: (String) -> Void
    private let search = UISearchController(searchResultsController: nil)
    private var matches: [Match] = []
    private var archived: [Match] = []
    /// Where the archive search goes on from; nil before it starts, 0 once it reached the start.
    private var archiveCursor: Int?
    private var searching = false
    private var query = ""

    init(controller: AgentChatController, onReveal: @escaping (String) -> Void) {
        self.controller = controller
        self.onReveal = onReveal
        super.init(style: .insetGrouped)
        title = "Find in Conversation"
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func inSheet() -> UINavigationController {
        let navigation = UINavigationController(rootViewController: self)
        navigation.modalPresentationStyle = .pageSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        return navigation
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        search.searchResultsUpdater = self
        search.searchBar.delegate = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = "Search messages and steps"
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "match")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        search.searchBar.becomeFirstResponder()
    }

    func updateSearchResults(for searchController: UISearchController) {
        let next = searchController.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard next != query else { return }
        query = next
        archived = []
        archiveCursor = nil
        matches = next.isEmpty ? [] : (controller.transcript?.items ?? []).compactMap { item in
            guard let text = AgentTranscriptSearch.searchableText(item),
                  let range = text.range(of: next, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
            return Match(id: item.id, text: Self.excerpt(text, around: range), detail: Self.kind(item), archived: false)
        }
        tableView.reloadData()
    }

    private var canSearchArchive: Bool {
        !query.isEmpty && controller.earlierHidden > 0 && archiveCursor != 0
    }

    private func searchArchive() {
        guard canSearchArchive, !searching else { return }
        searching = true
        tableView.reloadData()
        let query = query
        Task { [weak self] in
            guard let self else { return }
            defer {
                searching = false
                tableView.reloadData()
            }
            guard let page = try? await controller.searchEarlier(query, before: archiveCursor), query == self.query else { return }
            let held = Set(matches.map(\.id) + archived.map(\.id))
            let found = page.items.compactMap { item -> Match? in
                guard !held.contains(item.id), let text = AgentTranscriptSearch.searchableText(item),
                      let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
                return Match(id: item.id, text: Self.excerpt(text, around: range), detail: Self.kind(item) + " · Earlier", archived: true)
            }
            archived = found + archived
            archiveCursor = page.start
        }
    }

    private static func kind(_ item: AgentChatItem) -> String {
        switch item.kind {
        case .user: "You"
        case .assistant: "Reply"
        default: "Step"
        }
    }

    /// A line or so around the match.
    private static func excerpt(_ text: String, around range: Range<String.Index>) -> String {
        let start = text.index(range.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 80, limitedBy: text.endIndex) ?? text.endIndex
        let line = text[start..<end].split(whereSeparator: \.isNewline).joined(separator: " ")
        return (start > text.startIndex ? "…" : "") + line + (end < text.endIndex ? "…" : "")
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? matches.count : archived.count + (canSearchArchive ? 1 : 0)
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == 0, !query.isEmpty else { return nil }
        return matches.isEmpty ? "No matches in the messages shown." : matches.count == 1 ? "1 match" : "\(matches.count) matches"
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "match", for: indexPath)
        var content = UIListContentConfiguration.subtitleCell()
        if indexPath.section == 1, indexPath.row == archived.count {
            content.text = searching ? "Searching…" : archived.isEmpty ? "Search Earlier Messages" : "Search Further Back"
            content.textProperties.color = .tintColor
            content.image = AppIcon.history.systemImage
        } else {
            let match = indexPath.section == 0 ? matches[indexPath.row] : archived[indexPath.row]
            content.text = match.text
            content.textProperties.numberOfLines = 3
            content.secondaryText = match.detail
            content.secondaryTextProperties.color = .secondaryLabel
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 1, indexPath.row == archived.count {
            searchArchive()
            return
        }
        let match = indexPath.section == 0 ? matches[indexPath.row] : archived[indexPath.row]
        dismiss(animated: true) { [onReveal] in onReveal(match.id) }
    }
}

/// A long question's form in a sheet that starts at half the screen, so the
/// conversation stays in view above it.
final class AgentQuestionSheetController: UIViewController {
    let form = AgentQuestionView()

    init() {
        super.init(nibName: nil, bundle: nil)
        title = "Question"
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func inSheet() -> UINavigationController {
        let navigation = UINavigationController(rootViewController: self)
        navigation.modalPresentationStyle = .pageSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
        }
        return navigation
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        form.glass.effect = nil
        form.isHidden = false
        form.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(form)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            form.topAnchor.constraint(equalTo: guide.topAnchor),
            form.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor, constant: -16),
            form.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor, constant: 16),
            form.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor),
            form.bottomAnchor.constraint(lessThanOrEqualTo: guide.bottomAnchor),
        ])
        let fills = form.bottomAnchor.constraint(equalTo: guide.bottomAnchor)
        fills.priority = .defaultLow
        fills.isActive = true
    }
}
