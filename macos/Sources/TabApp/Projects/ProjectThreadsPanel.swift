import AppKit
import Combine
import TabClient
import TabCore
import TabProtocol

/// Which threads the Threads panel lists.
enum ProjectThreadFilter: String, CaseIterable, Sendable {
    case all, active, needsYou, archived

    var title: String {
        switch self {
        case .all: "All"
        case .active: "Active"
        case .needsYou: "Needs you"
        case .archived: "Archived"
        }
    }

    /// Whether `thread` belongs under this filter.
    func includes(_ thread: ProjectThread) -> Bool {
        switch self {
        case .all: !thread.archived
        case .active: !thread.archived && (thread.status == .working || thread.status == .waiting)
        case .needsYou: !thread.archived && ProjectThreadPresentation.needsYou(thread)
        case .archived: thread.archived
        }
    }
}

/// What a thread row shows, kept apart from the views so it can be tested.
enum ProjectThreadPresentation {
    /// The threads matching `filter` whose title, note or model contains `query`, in order.
    static func filter(_ threads: [ProjectThread], filter: ProjectThreadFilter,
                       query: String) -> [ProjectThread] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return threads.filter { thread in
            guard filter.includes(thread) else { return false }
            guard !query.isEmpty else { return true }
            let lanes = thread.lanes.flatMap { [$0.name, $0.branch] }
            return ([thread.title, thread.note, thread.model, thread.group, thread.profile?.rawValue, thread.routingReason]
                    + lanes)
                .contains { $0?.localizedCaseInsensitiveContains(query) == true }
        }
    }

    /// Whether the thread waits on the person: a question, an approval or a failure. A finished
    /// reply the person hasn't read doesn't count; it shows as done.
    static func needsYou(_ thread: ProjectThread) -> Bool {
        thread.status == .waiting || thread.status == .failed
            || thread.attention == .needsApproval || thread.attention == .needsInput || thread.attention == .failed
    }

    static func mark(_ thread: ProjectThread) -> ProjectStatusMark.State {
        if thread.status == .failed || thread.attention == .failed { return .failed }
        if thread.status == .working { return .working }
        if thread.status == .waiting || thread.attention == .needsApproval || thread.attention == .needsInput {
            return .attention
        }
        if thread.status == .idle && thread.turnCount > 0 { return .done }
        return .none
    }

    /// The lane's branch and the repositories it spans, such as "invoice-export in api, web";
    /// nil for a thread in the project's folder.
    static func lane(_ thread: ProjectThread, repositoryName: (RepositoryId) -> String?) -> String? {
        guard let first = thread.lanes.first else { return nil }
        let names = thread.lanes.map { repositoryName($0.repository) ?? $0.name }
        return "\(first.branch ?? first.name) in \(names.joined(separator: ", "))"
    }

    /// Whether the thread has work on a branch the project can merge.
    static func mergeable(_ thread: ProjectThread) -> Bool {
        thread.lanes.contains { $0.branch != nil && $0.base != nil }
    }

    /// What merging did, in one sentence.
    static func mergeSummary(_ outcomes: [ProjectMergeOutcome]) -> (text: String, failed: Bool) {
        if let conflict = outcomes.first(where: { $0.result == .conflicts }) {
            let files = conflict.files.prefix(3).joined(separator: ", ") + (conflict.files.count > 3 ? "…" : "")
            return ("Nothing merged: \(conflict.name) conflicts in \(files).", true)
        }
        if let blocked = outcomes.first(where: { $0.result == .blocked }) {
            return ("Nothing merged: \(blocked.message ?? "\(blocked.name) can't merge").", true)
        }
        let merged = outcomes.filter { $0.result == .merged }
        guard !merged.isEmpty else { return ("Everything in the lane is already merged.", false) }
        let into = merged.map { "\($0.name) into \($0.base ?? "its base")" }.joined(separator: ", ")
        return ("Merged \(into).", false)
    }

    /// The muted line under the title: why it waits, else its note, else its model and age.
    @MainActor
    static func detail(_ thread: ProjectThread, now: Date = Date()) -> String {
        switch thread.attention {
        case .needsApproval?: return "Waiting for approval"
        case .needsInput?: return "Waiting for answer"
        case .failed?: return "Failed"
        default: break
        }
        if thread.status == .failed { return "Failed" }
        if thread.status == .waiting { return "Waiting for you" }
        if let note = thread.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty { return note }
        let parts = [thread.profile?.title, thread.model, thread.group.map { "#\($0)" },
                     (thread.updatedAt ?? thread.createdAt).map { ProjectFormat.relative($0, now: now) }]
        let line = parts.compactMap(\.self).joined(separator: " · ")
        return line.isEmpty ? (thread.status == .working ? "Working" : "Not started") : line
    }

    static func count(_ count: Int) -> String {
        count == 1 ? "1 thread" : "\(count) threads"
    }
}

/// The Threads tab of a project: every thread the coordinator or the person
/// started, with a search box and a status filter on top, newest first. Clicking a thread
/// opens its agent pane; the footer starts a new one.
@MainActor
final class ProjectThreadsPanelContent: RightPanelContent {
    let panelId = ProjectPanelRegistry.threadsId
    let view: NSView

    private let model: AppModel
    private let callbacks: ProjectPanelCallbacks
    private let card = NativePanelCard()
    private let footer = RightSidebarFooter()
    private let spinner = Spinner()
    private var refreshButton: ChromeButton?
    private var addButton: ChromeButton?
    private let searchBox = ProjectSearchBox(placeholder: "Search threads")
    private let filterPicker = ProjectPillPicker(titles: ProjectThreadFilter.allCases.map(\.title))
    private let scroll = ScrollView()
    private let stack = NSStackView()
    private let message = NativeMessageView()
    private lazy var reloader = ProjectReloadCoalescer { [weak self] in await self?.load() }
    private var changes: AnyCancellable?
    private var composer: NSPopover?

    private(set) var target: ProjectPanelTarget?
    private(set) var threads: [ProjectThread] = []
    /// The model's copy of the threads when the panel last looked at it.
    private var modelThreads: [ProjectThread]?
    /// The thread the list last showed as open.
    private var shownActive: SessionId?
    private(set) var filter: ProjectThreadFilter = .all
    private(set) var query = ""
    private var failure: String?
    private var loaded = false
    private var visible = false

    init(model: AppModel, callbacks: ProjectPanelCallbacks) {
        self.model = model
        self.callbacks = callbacks
        view = card
        build()
        currentRepositoryDidChange(model.currentRepository)
    }

    private func build() {
        card.theme = model.theme
        card.drawsCard = false
        card.setAccessibilityLabel("Threads")
        footer.theme = model.theme
        footer.title = "Threads"
        addButton = footer.addButton(.plus, label: "New Thread") { [weak self] in self?.showComposer() }
        refreshButton = footer.addButton(.refresh, label: "Refresh") { [weak self] in self?.reload() }
        spinner.isHidden = true
        footer.setSpinner(spinner)

        searchBox.onChange = { [weak self] text in
            self?.query = text
            self?.render()
        }
        filterPicker.onSelect = { [weak self] index in
            self?.setFilter(ProjectThreadFilter.allCases[index])
        }
        let top = NSStackView(views: [searchBox, filterPicker])
        top.orientation = .vertical
        top.alignment = .leading
        top.spacing = Metrics.gutter
        top.edgeInsets = NSEdgeInsets(top: 0, left: RightSidebarFooter.innerInset, bottom: Metrics.gutter,
                                      right: RightSidebarFooter.outerInset)
        searchBox.widthAnchor.constraint(equalTo: top.widthAnchor, constant: -(top.edgeInsets.left + top.edgeInsets.right)).isActive = true

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 0, left: RightSidebarFooter.innerInset - 4, bottom: Metrics.gutter,
                                        right: RightSidebarFooter.outerInset - 4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.content.addSubview(stack)
        stack.pinEdges(to: scroll.content)
        message.theme = model.theme
        message.isHidden = true

        for subview in [top, scroll, message, footer] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            top.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            top.topAnchor.constraint(equalTo: card.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor),
            message.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            message.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            message.topAnchor.constraint(equalTo: top.bottomAnchor),
            message.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        card.onColorsChange = { [weak self] in self?.render() }
        render()
    }

    // MARK: RightPanelContent

    func currentRepositoryDidChange(_ project: Repository?) {
        let next = ProjectPanelTarget(project)
        guard next != target else { return }
        target = next
        threads = []
        modelThreads = nil
        failure = nil
        loaded = false
        composer?.close()
        render()
        if visible { reload() }
    }

    func didShow() {
        visible = true
        changes = model.changes.sink { [weak self] changes in
            guard changes.contains(.activity) || changes.contains(.state) else { return }
            self?.modelChanged(changes)
        }
        reload()
    }

    func didHide() {
        visible = false
        changes = nil
        composer?.close()
    }

    func focusContent() {
        searchBox.focus()
    }

    /// Follows the model's copy of the threads, which it reads again whenever the server reports
    /// a project change, rather than asking the server on every model change: agents change the
    /// model many times a second, and each read rebuilt the list under the pointer.
    private func modelChanged(_ changes: Set<ModelChange>) {
        if changes.contains(.state) {
            let next = ProjectPanelTarget(model.currentRepository)
            if next != target {
                currentRepositoryDidChange(model.currentRepository)
                return
            }
        }
        guard let target else { return }
        if let cached = model.projectThreads[target.id], cached != modelThreads {
            modelThreads = cached
            if cached != threads || !loaded || failure != nil {
                threads = cached
                failure = nil
                loaded = true
                render()
                return
            }
        }
        if callbacks.activeThread(target.id) != shownActive { render() }
    }

    // MARK: Loading

    func reload() {
        guard target != nil else { return }
        reloader.request()
    }

    private func load() async {
        guard let target else { return }
        guard let client = model.sideClient(for: target.id) else {
            failure = loaded ? nil : "Connecting…"
            render()
            return
        }
        setBusy(true)
        defer { setBusy(false) }
        do {
            let reply = try await client.projectRequest(.listThreads(project: target.id))
            guard self.target == target else { return }
            guard case .threads(let list) = reply else { throw ClientError.unexpectedReply("threads") }
            threads = list
            failure = nil
            loaded = true
        } catch {
            guard self.target == target else { return }
            failure = ProjectFormat.error(error)
        }
        render()
    }

    private func setBusy(_ busy: Bool) {
        spinner.isHidden = !busy
        refreshButton?.isHidden = busy
    }

    func setFilter(_ filter: ProjectThreadFilter) {
        self.filter = filter
        if let index = ProjectThreadFilter.allCases.firstIndex(of: filter) { filterPicker.selected = index }
        render()
    }

    // MARK: Rendering

    /// The threads the list shows now.
    var shownThreads: [ProjectThread] {
        ProjectThreadPresentation.filter(threads, filter: filter, query: query)
    }

    /// The rows shown now.
    var rows: [ProjectThreadRow] { stack.arrangedSubviews.compactMap { $0 as? ProjectThreadRow } }
    var messageText: String { message.isHidden ? "" : message.text }

    private func render() {
        let theme = model.theme
        footer.title = loaded && !threads.isEmpty ? ProjectThreadPresentation.count(threads.count) : "Threads"
        addButton?.isEnabled = target != nil
        shownActive = target.flatMap { callbacks.activeThread($0.id) }
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        guard target != nil else {
            showPlaceholder("No project open", detail: "Open a project to see its threads.", icon: .layers)
            return
        }
        if let failure, threads.isEmpty {
            showMessage(failure)
            return
        }
        if !loaded {
            showMessage("Loading…")
            return
        }
        if threads.isEmpty {
            showPlaceholder("No threads yet.",
                            detail: "Ask the coordinator to work on something and its threads will show up here.",
                            icon: .conversation)
            return
        }
        let shown = shownThreads
        if shown.isEmpty {
            showPlaceholder("No threads match.", detail: "Try another filter or search.", icon: .search)
            return
        }
        message.isHidden = true
        scroll.isHidden = false
        let active = shownActive
        for thread in shown {
            let lane = ProjectThreadPresentation.lane(thread, repositoryName: callbacks.repositoryName)
            let row = ProjectThreadRow(thread: thread, lane: lane, theme: theme)
            row.isSelected = thread.id == active
            row.onClick = { [weak self] in self?.open(thread) }
            row.menuProvider = { [weak self] in self?.menu(for: thread) }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor,
                                       constant: -(stack.edgeInsets.left + stack.edgeInsets.right)).isActive = true
        }
    }

    private func showMessage(_ text: String) {
        message.set(text)
        message.isHidden = text.isEmpty
        scroll.isHidden = true
    }

    private func showPlaceholder(_ title: String, detail: String, icon: AppIcon) {
        message.setPlaceholder(title, detail: detail, icon: icon)
        message.isHidden = false
        scroll.isHidden = true
    }

    // MARK: Actions

    private func open(_ thread: ProjectThread) {
        guard let target else { return }
        callbacks.openThread(thread, target.id)
        render()
    }

    func menu(for thread: ProjectThread) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ActionMenuItem("Open Thread") { [weak self] in self?.open(thread) })
        let running = thread.status == .working || thread.status == .waiting
        if !thread.lanes.isEmpty {
            menu.addItem(ActionMenuItem("Open Lane") { [weak self] in
                guard let self, let target = self.target else { return }
                self.callbacks.openLane(thread, target.id)
            })
            if ProjectThreadPresentation.mergeable(thread), !running {
                menu.addItem(.separator())
                menu.addItem(ActionMenuItem("Merge Lane") { [weak self] in self?.merge(thread, clean: false) })
                menu.addItem(ActionMenuItem("Merge and Remove Worktrees") { [weak self] in self?.merge(thread, clean: true) })
            }
            if thread.lanes.contains(where: \.owned), !running {
                menu.addItem(ActionMenuItem("Remove Worktrees…") { [weak self] in self?.clean(thread) })
            }
        }
        if running {
            menu.addItem(ActionMenuItem("Stop Thread") { [weak self] in self?.stop(thread) })
        } else {
            let archiveTitle = thread.archived ? "Unarchive Thread" : "Archive Thread"
            menu.addItem(ActionMenuItem(archiveTitle) { [weak self] in self?.setArchived(thread, archived: !thread.archived) })
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem("Delete Thread") { [weak self] in self?.delete(thread) })
        }
        return menu
    }

    private func merge(_ thread: ProjectThread, clean: Bool) {
        guard let target, let client = model.sideClient(for: target.id) else { return }
        setBusy(true)
        Task { @MainActor [weak self] in
            defer { self?.setBusy(false) }
            do {
                let reply = try await client.projectRequest(.mergeThread(project: target.id, thread: thread.id, clean: clean))
                guard let self, case .merged(let outcomes, let list) = reply else { return }
                if self.target == target {
                    self.threads = list
                    self.render()
                }
                let summary = ProjectThreadPresentation.mergeSummary(outcomes)
                self.model.presenter?.showToast(summary.text, style: summary.failed ? .error : .success)
            } catch {
                self?.toast("Couldn't merge the lane: \(ProjectFormat.error(error))")
            }
        }
    }

    private func clean(_ thread: ProjectThread) {
        guard let target, let client = model.sideClient(for: target.id) else { return }
        let owned = thread.lanes.filter(\.owned)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let confirmed = await self.model.presenter?.confirm(
                title: "Remove the worktrees of “\(thread.title)”?",
                message: "Removes \(owned.map(\.directory).joined(separator: ", ")) and archives the thread. "
                    + "Branches whose work is merged are deleted with them.",
                confirm: "Remove", destructive: true) ?? false
            guard confirmed else { return }
            do {
                try await self.cleanRequest(client, target: target, thread: thread, force: false)
            } catch {
                let force = await self.model.presenter?.confirm(
                    title: "Remove them anyway?",
                    message: "\(ProjectFormat.error(error)) Uncommitted changes are lost; unmerged branches are kept.",
                    confirm: "Remove Anyway", destructive: true) ?? false
                guard force else { return }
                do {
                    try await self.cleanRequest(client, target: target, thread: thread, force: true)
                } catch {
                    self.toast("Couldn't remove the worktrees: \(ProjectFormat.error(error))")
                }
            }
        }
    }

    private func cleanRequest(_ client: ServerAPI, target: ProjectPanelTarget, thread: ProjectThread,
                              force: Bool) async throws {
        let reply = try await client.projectRequest(.cleanThread(project: target.id, thread: thread.id, force: force))
        guard self.target == target, case .threads(let list) = reply else { return }
        threads = list
        render()
    }

    private func setArchived(_ thread: ProjectThread, archived: Bool) {
        guard let target, let client = model.sideClient(for: target.id) else { return }
        Task { @MainActor [weak self] in
            do {
                let reply = try await client.projectRequest(.archiveThread(project: target.id, thread: thread.id, archived: archived))
                guard let self, self.target == target else { return }
                if case .threads(let list) = reply {
                    self.threads = list
                    self.render()
                }
            } catch {
                self?.toast("Couldn't update the thread: \(ProjectFormat.error(error))")
            }
        }
    }

    private func stop(_ thread: ProjectThread) {
        guard let target, let client = model.client(for: target.id) else { return }
        Task { @MainActor [weak self] in
            do {
                _ = try await client.agentChat(.stop(session: thread.id, descendants: true))
            } catch {
                self?.toast("Couldn't stop the thread: \(ProjectFormat.error(error))")
            }
            self?.reload()
        }
    }

    private func delete(_ thread: ProjectThread) {
        guard let target, let client = model.sideClient(for: target.id) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let worktrees = thread.lanes.contains(where: \.owned) ? " The worktrees the project made for it are removed too." : ""
            let confirmed = await self.model.presenter?.confirm(
                title: "Delete “\(thread.title)”?",
                message: "Its conversation is removed for good.\(worktrees)", confirm: "Delete", destructive: true) ?? false
            guard confirmed else { return }
            do {
                try await self.deleteRequest(client, target: target, thread: thread, force: false)
            } catch {
                let force = await self.model.presenter?.confirm(
                    title: "Delete anyway?",
                    message: "\(ProjectFormat.error(error)) Uncommitted changes in its worktrees are lost.",
                    confirm: "Delete Anyway", destructive: true) ?? false
                guard force else { return }
                do {
                    try await self.deleteRequest(client, target: target, thread: thread, force: true)
                } catch {
                    self.toast("Couldn't delete the thread: \(ProjectFormat.error(error))")
                }
            }
        }
    }

    private func deleteRequest(_ client: ServerAPI, target: ProjectPanelTarget, thread: ProjectThread,
                               force: Bool) async throws {
        let wasOpen = callbacks.activeThread(target.id) == thread.id
        let reply = try await client.projectRequest(.deleteThread(project: target.id, thread: thread.id, force: force))
        if wasOpen { model.closeProjectThread(in: target.id) }
        guard self.target == target, case .threads(let list) = reply else { return }
        threads = list
        render()
    }

    private func toast(_ text: String) {
        model.presenter?.showToast(text, style: .error)
    }

    // MARK: New thread

    private func showComposer() {
        guard let target, let anchor = addButton else { return }
        composer?.close()
        let links = model.projectSnapshot(for: target.id)?.config.repositories ?? []
        let repositories = links.map { link in
            (id: link.repository, name: callbacks.repositoryName(link.repository) ?? "Repository")
        }
        let controller = ProjectThreadComposer(theme: model.theme, repositories: repositories)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        controller.onCancel = { [weak popover] in popover?.close() }
        controller.onSubmit = { [weak self, weak controller] draft in
            controller?.setBusy(true)
            self?.createThread(draft) { ok in
                controller?.setBusy(false)
                if ok { popover.close() }
            }
        }
        composer = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        controller.focus()
        if let client = model.sideClient(for: target.id) {
            Task { @MainActor [weak controller] in
                if let state = try? await client.agentProviders() {
                    let choices = ProjectModelRules.providers(state)
                    controller?.setProviders(choices)
                }
            }
        }
    }

    private func createThread(_ draft: ProjectThreadComposer.Draft, completion: @escaping @MainActor (Bool) -> Void) {
        guard let target, let client = model.sideClient(for: target.id) else {
            toast("Not connected to the project's computer.")
            completion(false)
            return
        }
        let request: ProjectThreadCreate
        do {
            request = try draft.request(project: target.id)
        } catch {
            toast(draft.branch.map { (try? ProjectLane.validateBranch($0)) == nil } == true
                ? "That branch name isn't valid." : "The title or task is too long.")
            completion(false)
            return
        }
        Task { @MainActor [weak self] in
            do {
                let reply = try await client.projectRequest(.createThread(request))
                guard case .thread(let snapshot) = reply else { throw ClientError.unexpectedReply("thread") }
                completion(true)
                guard let self else { return }
                await self.load()
                let thread = self.threads.first { $0.id == snapshot.session }
                    ?? ProjectThread(id: snapshot.session, title: draft.title ?? Self.title(from: draft.prompt),
                                     provider: snapshot.provider, providerID: snapshot.providerID,
                                     model: snapshot.model, status: snapshot.status)
                self.callbacks.openThread(thread, target.id)
            } catch {
                self?.toast("Couldn't start the thread: \(ProjectFormat.error(error))")
                completion(false)
            }
        }
    }

    /// A short title from the task's first line.
    static func title(from prompt: String) -> String {
        let line = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 60 ? String(trimmed.prefix(59)) + "…" : trimmed
    }
}

// MARK: - Views

/// One thread: the provider's logo with its status, its title and a muted detail line.
final class ProjectThreadRow: ProjectRowView {
    let thread: ProjectThread
    private let logo = NSImageView()
    private let mark = ProjectStatusMark()
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField

    init(thread: ProjectThread, lane: String? = nil, theme: AppTheme) {
        self.thread = thread
        titleLabel = makeLabel(thread.title.isEmpty ? "Untitled thread" : thread.title, font: AppFont.bodyMedium)
        let detail = ProjectThreadPresentation.detail(thread)
        detailLabel = makeLabel(lane.map { "\($0) · \(detail)" } ?? detail, font: AppFont.small)
        super.init(frame: .zero)
        self.theme = theme
        logo.translatesAutoresizingMaskIntoConstraints = false
        logo.imageScaling = .scaleProportionallyUpOrDown
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 2
        titleLabel.cell?.truncatesLastVisibleLine = true
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        mark.theme = theme
        mark.state = ProjectThreadPresentation.mark(thread)

        let text = NSStackView(views: [titleLabel, detailLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.translatesAutoresizingMaskIntoConstraints = false
        for view in [logo, text, mark] as [NSView] { addSubview(view) }
        NSLayoutConstraint.activate([
            logo.widthAnchor.constraint(equalToConstant: 16),
            logo.heightAnchor.constraint(equalToConstant: 16),
            logo.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            logo.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            text.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: 8),
            text.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            text.trailingAnchor.constraint(equalTo: mark.leadingAnchor, constant: -6),
            mark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            mark.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            titleLabel.widthAnchor.constraint(equalTo: text.widthAnchor),
            detailLabel.widthAnchor.constraint(equalTo: text.widthAnchor),
        ])
        setAccessibilityLabel("\(titleLabel.stringValue). \(detailLabel.stringValue)")
        var tipParts = [thread.title]
        if let reason = thread.routingReason, !reason.isEmpty { tipParts.append("Route: \(reason)") }
        for lane in thread.lanes {
            tipParts.append("Lane: \(lane.directory)" + (lane.branch.map { " (\($0)\(lane.base.map { " → \($0)" } ?? ""))" } ?? ""))
        }
        toolTip = tipParts.joined(separator: "\n")
        themeDidChange()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        let width = titleLabel.frame.width
        if width > 0, titleLabel.preferredMaxLayoutWidth != width {
            titleLabel.preferredMaxLayoutWidth = width
            titleLabel.invalidateIntrinsicContentSize()
        }
    }

    override func themeDidChange() {
        super.themeDidChange()
        logo.image = AgentLogo.image(for: thread.provider.activityProvider, size: 16, theme: theme)
        titleLabel.textColor = theme.fg
        detailLabel.textColor = ProjectThreadPresentation.mark(thread) == .failed ? theme.danger : theme.fgMuted
    }
}

/// A rounded search field with a magnifying glass and a placeholder.
final class ProjectSearchBox: ThemedView, NSTextFieldDelegate {
    var onChange: ((String) -> Void)?
    private let glyph = NSImageView()
    let field = NSTextField(string: "")
    private let placeholder: String

    init(placeholder: String) {
        self.placeholder = placeholder
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = AppFont.body
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        field.setAccessibilityLabel(placeholder)
        field.translatesAutoresizingMaskIntoConstraints = false
        glyph.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glyph)
        addSubview(field)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
            glyph.widthAnchor.constraint(equalToConstant: 14),
            glyph.heightAnchor.constraint(equalToConstant: 14),
            field.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var text: String { field.stringValue }

    func focus() {
        window?.makeFirstResponder(field)
    }

    func controlTextDidChange(_ notification: Notification) {
        onChange?(field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        if field.stringValue.isEmpty {
            window?.makeFirstResponder(nil)
        } else {
            field.stringValue = ""
            onChange?("")
        }
        return true
    }

    override func themeDidChange() {
        layer?.backgroundColor = theme.hover.cgColor
        glyph.image = AppIcon.search.image(size: 14, color: theme.fgMuted)
        field.textColor = theme.fg
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: theme.fgMuted, .font: AppFont.body,
        ])
    }
}

/// A row of pills, one of them chosen.
final class ProjectPillPicker: ThemedView {
    var onSelect: ((Int) -> Void)?
    var selected = 0 { didSet { if selected != oldValue { themeDidChange() } } }
    private var pills: [ProjectPill] = []

    init(titles: [String]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        pills = titles.enumerated().map { index, title in
            let pill = ProjectPill(title: title)
            pill.onClick = { [weak self] in
                guard let self else { return }
                self.selected = index
                self.onSelect?(index)
            }
            return pill
        }
        let row = NSStackView(views: pills)
        row.orientation = .horizontal
        row.spacing = 4
        addSubview(row)
        row.pinEdges(to: self)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        themeDidChange()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func themeDidChange() {
        for (index, pill) in pills.enumerated() {
            pill.theme = theme
            pill.isOn = index == selected
        }
    }
}

/// One pill of `ProjectPillPicker`.
final class ProjectPill: HoverView {
    var onClick: (() -> Void)?
    var isOn = false { didSet { update() } }
    private let label: NSTextField

    init(title: String) {
        label = makeLabel(title, font: AppFont.footnoteMedium)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func hoverDidChange() { update() }
    override func themeDidChange() { update() }

    private func update() {
        let fill: NSColor? = isOn ? theme.sidebarSelection : (isHovered ? theme.hover : nil)
        layer?.backgroundColor = fill?.cgColor
        label.textColor = isOn ? theme.fg : theme.fgMuted
        setAccessibilityValue(isOn ? 1 : 0)
    }
}

/// The New Thread popover: an optional title, routing/provider choice, where it works and the task.
final class ProjectThreadComposer: NSViewController {
    enum RouteChoice: Equatable {
        case projectDefault
        case profile(ProjectModelProfile)
        case provider(ProjectProviderChoice)
    }

    /// What the person filled in, turned into a request by `request(project:)`.
    struct Draft: Equatable {
        var title: String?
        var prompt: String
        var route: RouteChoice = .projectDefault
        /// The linked repository the thread works in; nil for the project's folder.
        var repository: RepositoryId?
        /// The branch of a new worktree lane in `repository`; nil to work in it as it is.
        var branch: String?
        var reportToCoordinator = false

        func request(project: ProjectId) throws(ErrorCode) -> ProjectThreadCreate {
            var request: ProjectThreadCreate
            switch route {
            case .projectDefault:
                request = ProjectThreadCreate(project: project, title: title, prompt: prompt)
            case .profile(let profile):
                request = ProjectThreadCreate(project: project, title: title, prompt: prompt, profile: profile)
            case .provider(let choice):
                request = ProjectThreadCreate(project: project, title: title, prompt: prompt,
                                              provider: choice.kind, providerID: choice.id)
            }
            if let repository {
                request.repositories = [repository]
                request.worktree = branch
            }
            request.reportToCoordinator = reportToCoordinator
            try request.validate()
            return request
        }
    }

    typealias RepositoryChoice = (id: RepositoryId, name: String)

    var onSubmit: ((Draft) -> Void)?
    var onCancel: (() -> Void)?
    private let theme: AppTheme
    private let repositories: [RepositoryChoice]
    private let titleField = NSTextField(string: "")
    private let routePopup = NSPopUpButton()
    private var routeChoices: [RouteChoice] = [.projectDefault] + ProjectModelProfile.allCases.map(RouteChoice.profile)
    let wherePopup = NSPopUpButton()
    let branchField = NSTextField(string: "")
    private var branchRow: NSView?
    let reportCheckbox = NSButton(checkboxWithTitle: "Report to coordinator", target: nil, action: nil)
    private let prompt = ProjectTextBox(placeholder: "What should the thread do?")
    private let startButton = PillButton("Start Thread", style: .primary)
    private let cancelButton = PillButton("Cancel")
    private let spinner = Spinner()

    init(theme: AppTheme, repositories: [RepositoryChoice] = []) {
        self.theme = theme
        self.repositories = repositories
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        let root = ThemedView(frame: NSRect(x: 0, y: 0, width: 320, height: 330))
        root.theme = theme
        let heading = makeLabel("New thread", font: AppFont.header, color: theme.fg)
        titleField.placeholderString = "Title (optional)"
        titleField.font = AppFont.body
        titleField.bezelStyle = .roundedBezel
        titleField.translatesAutoresizingMaskIntoConstraints = false
        routePopup.controlSize = .small
        routePopup.font = AppFont.small
        routePopup.setAccessibilityLabel("Model routing")
        rebuildRouteMenu(providers: [])
        let routeRow = row("Model", routePopup)

        wherePopup.controlSize = .small
        wherePopup.font = AppFont.small
        wherePopup.setAccessibilityLabel("Where the thread works")
        wherePopup.addItem(withTitle: "Project folder")
        for repository in repositories { wherePopup.addItem(withTitle: repository.name) }
        wherePopup.target = self
        wherePopup.action = #selector(whereChanged)
        let whereRow = row("Where", wherePopup)
        whereRow.isHidden = repositories.isEmpty
        branchField.placeholderString = "New worktree branch (optional)"
        branchField.font = AppFont.small
        branchField.controlSize = .small
        branchField.bezelStyle = .roundedBezel
        branchField.setAccessibilityLabel("Branch")
        branchField.delegate = self
        let branchRow = row("Branch", branchField)
        branchRow.isHidden = true
        self.branchRow = branchRow
        reportCheckbox.state = .off
        reportCheckbox.font = AppFont.small
        reportCheckbox.controlSize = .small

        prompt.theme = theme
        prompt.textView.onSave = { [weak self] in self?.submit() }
        prompt.onChange = { [weak self] _ in self?.updateButton() }
        startButton.onPress = { [weak self] in self?.submit() }
        startButton.keyEquivalent = "\r"
        startButton.keyEquivalentModifierMask = .command
        cancelButton.onPress = { [weak self] in self?.onCancel?() }
        cancelButton.keyEquivalent = "\u{1b}"
        spinner.isHidden = true
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spinner, spacer, cancelButton, startButton])
        buttons.orientation = .horizontal
        buttons.spacing = Metrics.gutter
        let column = NSStackView(views: [heading, titleField, routeRow, whereRow, branchRow, reportCheckbox, prompt, buttons])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 10
        column.detachesHiddenViews = true
        column.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        root.addSubview(column)
        column.pinEdges(to: root)
        for view in [titleField, routeRow, whereRow, branchRow, prompt, buttons] as [NSView] {
            view.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -28).isActive = true
        }
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 320),
            prompt.heightAnchor.constraint(equalToConstant: 110),
        ])
        view = root
        updateButton()
    }

    /// A muted label beside a control, the control taking the rest of the width.
    private func row(_ label: String, _ control: NSView) -> NSStackView {
        let title = makeLabel(label, font: AppFont.small, color: theme.fgMuted)
        title.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [title, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Metrics.gutter
        return row
    }

    func setProviders(_ providers: [ProjectProviderChoice]) {
        rebuildRouteMenu(providers: providers)
    }

    private func rebuildRouteMenu(providers: [ProjectProviderChoice]) {
        let previous = selectedRoute
        routeChoices = [.projectDefault] + ProjectModelProfile.allCases.map(RouteChoice.profile)
            + providers.map(RouteChoice.provider)
        routePopup.removeAllItems()
        routePopup.addItem(withTitle: "Project default")
        for profile in ProjectModelProfile.allCases {
            routePopup.addItem(withTitle: "Profile: \(profile.title)")
        }
        for provider in providers {
            routePopup.addItem(withTitle: provider.title)
        }
        if let index = routeChoices.firstIndex(of: previous) {
            routePopup.selectItem(at: index)
        } else {
            routePopup.selectItem(at: 0)
        }
    }

    private var selectedRoute: RouteChoice {
        let index = routePopup.indexOfSelectedItem
        return routeChoices.indices.contains(index) ? routeChoices[index] : .projectDefault
    }

    /// The linked repository chosen under Where; nil for the project's folder.
    private var selectedRepository: RepositoryId? {
        let index = wherePopup.indexOfSelectedItem - 1
        return repositories.indices.contains(index) ? repositories[index].id : nil
    }

    /// Chooses where the thread works: a linked repository, or nil for the project's folder.
    func selectRepository(_ repository: RepositoryId?) {
        let index = repository.flatMap { id in repositories.firstIndex { $0.id == id } }
        wherePopup.selectItem(at: index.map { $0 + 1 } ?? 0)
        whereChanged()
    }

    @objc private func whereChanged() {
        branchRow?.isHidden = selectedRepository == nil
        updateButton()
    }

    private var branch: String? {
        guard selectedRepository != nil else { return nil }
        let branch = branchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return branch.isEmpty ? nil : branch
    }

    /// What the popover would start now.
    var draft: Draft {
        let title = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return Draft(title: title.isEmpty ? nil : title,
                     prompt: prompt.string.trimmingCharacters(in: .whitespacesAndNewlines),
                     route: selectedRoute, repository: selectedRepository, branch: branch,
                     reportToCoordinator: reportCheckbox.state == .on)
    }

    func focus() {
        view.window?.makeFirstResponder(prompt.textView)
    }

    func setBusy(_ busy: Bool) {
        spinner.isHidden = !busy
        busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        titleField.isEnabled = !busy
        routePopup.isEnabled = !busy
        wherePopup.isEnabled = !busy
        branchField.isEnabled = !busy
        reportCheckbox.isEnabled = !busy
        prompt.isEditable = !busy
        startButton.isEnabled = !busy && canStart
    }

    private var hasPrompt: Bool { !prompt.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// A task, and a branch Git would take when one is typed.
    private var canStart: Bool {
        guard hasPrompt else { return false }
        guard let branch else { return true }
        return (try? ProjectLane.validateBranch(branch)) != nil
    }

    private func updateButton() {
        startButton.isEnabled = canStart
        branchField.textColor = branch.map { (try? ProjectLane.validateBranch($0)) == nil } == true ? theme.danger : theme.fg
    }

    private func submit() {
        guard canStart, startButton.isEnabled else { return }
        onSubmit?(draft)
    }
}

extension ProjectThreadComposer: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        updateButton()
    }
}
