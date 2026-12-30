import AppKit
import Combine
import TabClient
import TabCore
import TabProtocol

/// The sections the Threads list groups threads in, in this order.
enum ProjectThreadGroup: String, CaseIterable, Sendable {
    case needsYou, working, idle

    var title: String {
        switch self {
        case .needsYou: "Needs you"
        case .working: "Working"
        case .idle: "Idle"
        }
    }

    /// The section `thread` belongs in: waiting on the person first, then running, then the rest.
    static func of(_ thread: ProjectThread) -> ProjectThreadGroup {
        if ProjectThreadPresentation.needsYou(thread) { return .needsYou }
        if thread.status == .working || thread.phase != nil { return .working }
        return .idle
    }
}

/// What a thread row shows, kept apart from the views so it can be tested.
enum ProjectThreadPresentation {
    /// The threads in the list (archived ones, or the others) whose title, note, model or lane
    /// contains `query`, in order.
    static func filter(_ threads: [ProjectThread], archived: Bool, query: String) -> [ProjectThread] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return threads.filter { thread in
            guard thread.archived == archived else { return false }
            guard !query.isEmpty else { return true }
            let lanes = thread.lanes.flatMap { [$0.name, $0.branch] }
            return ([thread.title, thread.note, thread.model, thread.modelTitle, thread.latest, thread.group, thread.profile?.rawValue, thread.routingReason]
                    + lanes)
                .contains { $0?.localizedCaseInsensitiveContains(query) == true }
        }
    }

    /// `threads` in their sections, leaving out empty ones; each keeps the threads' order.
    static func groups(_ threads: [ProjectThread]) -> [(group: ProjectThreadGroup, threads: [ProjectThread])] {
        let sorted = Dictionary(grouping: threads, by: ProjectThreadGroup.of)
        return ProjectThreadGroup.allCases.compactMap { group in
            sorted[group].map { (group, $0) }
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
        if thread.status == .working || thread.phase == .checking || thread.phase == .merging { return .working }
        if thread.phase == .queued { return .none }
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

    /// What the thread waits on, when it waits on the person or failed; it leads the
    /// status line in the mark's color.
    static func state(_ thread: ProjectThread) -> String? {
        switch thread.attention {
        case .needsApproval?: return "Waiting for approval"
        case .needsInput?: return "Waiting for answer"
        case .failed?: return "Failed"
        default: break
        }
        if thread.status == .failed { return "Failed" }
        if thread.status == .waiting { return "Waiting for you" }
        return phase(thread) ?? quiet(thread)
    }

    /// What Tab does with the thread, when that isn't its agent's work.
    static func phase(_ thread: ProjectThread) -> String? {
        switch thread.phase {
        case .queued?: ["Queued", thread.latest].compactMap(\.self).joined(separator: " · ")
        case .checking?: "Checking its work"
        case .merging?: "Merging its lane"
        case nil: nil
        }
    }

    /// `No activity since 14:05`, for a working thread that may be stuck.
    static func quiet(_ thread: ProjectThread) -> String? {
        guard thread.status == .working, let since = thread.stalledSince else { return nil }
        return "No activity since \(since.formatted(date: .omitted, time: .shortened))"
    }

    /// The second line: what it waits on, then its note; or what it is doing.
    static func detail(_ thread: ProjectThread, now: Date = Date()) -> String {
        let note = thread.note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let state = state(thread) { return [state, note].compactMap(\.self).joined(separator: " · ") }
        if let note { return note }
        if let latest = thread.latest { return latest }
        switch thread.status {
        case .working: return "Working"
        default: return thread.turnCount > 0 ? "Done" : "Not started"
        }
    }

    /// The step a working thread is on, when its note already has the second line.
    static func step(_ thread: ProjectThread) -> String? {
        guard thread.status == .working, let latest = thread.latest, latest != detail(thread) else { return nil }
        return latest
    }

    /// The last line: how it was routed, its model, its group and where it works.
    static func meta(_ thread: ProjectThread, lane: String?) -> String {
        [thread.profile?.title, thread.modelTitle, thread.group.map { "#\($0)" }, lane].compactMap(\.self).joined(separator: " · ")
    }

    /// How long ago it last changed, such as "19h".
    static func age(_ thread: ProjectThread, now: Date = Date()) -> String? {
        guard let date = thread.updatedAt ?? thread.createdAt else { return nil }
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86_400: return "\(Int(seconds / 3600))h"
        case ..<(86_400 * 7): return "\(Int(seconds / 86_400))d"
        default: return "\(Int(seconds / (86_400 * 7)))w"
        }
    }

    static func count(_ count: Int) -> String {
        count == 1 ? "1 thread" : "\(count) threads"
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// A project's Threads pane, always open beside its coordinator: every thread the coordinator or the person started, under a
/// search box, grouped by what they need, newest first. Archived threads show from the footer's
/// inbox. Clicking a thread opens its conversation in place of the list, with a way back.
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
    private var archiveButton: ChromeButton?
    private let searchBox = ProjectSearchBox(placeholder: "Search threads")
    private let top = NSStackView()
    let header = ProjectThreadsHeader()
    private let scroll = ScrollView()
    private var scrollFade: ScrollEdgeFade?
    private let stack = NSStackView()
    private let message = NativeMessageView()
    private let detail = ProjectThreadDetailView()
    private lazy var reloader = ProjectReloadCoalescer { [weak self] in await self?.load() }
    private var changes: AnyCancellable?
    private var composer: NSPopover?

    private(set) var target: ProjectPanelTarget?
    private(set) var threads: [ProjectThread] = []
    /// The model's copy of the threads when the panel last looked at it.
    private var modelThreads: [ProjectThread]?
    /// The thread the panel last showed as open.
    private var shownActive: SessionId?
    /// Lists archived threads in place of the others.
    private(set) var showsArchived = false
    private(set) var collapsed: Set<ProjectThreadGroup> = []
    private(set) var query = ""
    private var failure: String?
    private var loaded = false
    private var visible = false
    /// Counts running times and reads working threads' steps again while the list is on screen.
    private var ticker: Timer?
    private var ticks = 0
    /// Whether the next read shows the footer's spinner; the ticker's own reads don't.
    private var showsBusy = false
    /// How often, in seconds, the list reads the steps of threads at work.
    static let stepInterval = 5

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
        archiveButton = footer.addButton(.inbox, label: "Archived Threads") { [weak self] in self?.toggleArchived() }
        addButton = footer.addButton(.plus, label: "New Thread") { [weak self] in self?.showComposer() }
        refreshButton = footer.addButton(.refresh, label: "Refresh") { [weak self] in self?.reload() }
        spinner.isHidden = true
        footer.setSpinner(spinner)

        searchBox.onChange = { [weak self] text in
            self?.query = text
            self?.render()
        }
        top.setViews([searchBox], in: .top)
        top.orientation = .vertical
        top.alignment = .leading
        top.edgeInsets = NSEdgeInsets(top: 0, left: Metrics.gutter, bottom: 4,
                                      right: RightSidebarFooter.outerInset)
        searchBox.widthAnchor.constraint(equalTo: top.widthAnchor, constant: -(top.edgeInsets.left + top.edgeInsets.right)).isActive = true

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 8, left: RightSidebarFooter.innerInset - 4, bottom: Metrics.gutter,
                                        right: RightSidebarFooter.outerInset - 4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.content.addSubview(stack)
        stack.pinEdges(to: scroll.content)
        message.theme = model.theme
        message.isHidden = true
        detail.theme = model.theme
        detail.isHidden = true
        header.theme = model.theme
        header.onBack = { [weak self] in self?.closeThread() }
        header.menuProvider = { [weak self] in
            guard let self, let thread = self.openThread else { return nil }
            return self.menu(for: thread)
        }

        for subview in [header, top, scroll, message, footer, detail] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            top.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            header.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            header.topAnchor.constraint(equalTo: card.topAnchor),
            top.topAnchor.constraint(equalTo: header.bottomAnchor),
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
            detail.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            detail.topAnchor.constraint(equalTo: header.bottomAnchor),
            detail.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        scrollFade = ScrollEdgeFade(scroll)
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
        showsArchived = false
        composer?.close()
        if let next, let cached = model.projectThreads[next.id] {
            threads = cached
            modelThreads = cached
            loaded = true
        }
        render()
        if visible { reload() }
        updateTicker()
    }

    func didShow() {
        if let current = ProjectPanelTarget(model.currentRepository), current != target {
            currentRepositoryDidChange(model.currentRepository)
        }
        visible = true
        changes = model.changes.sink { [weak self] changes in
            guard changes.contains(.activity) || changes.contains(.state) else { return }
            self?.modelChanged(changes)
        }
        if let target, let cached = model.projectThreads[target.id], cached != modelThreads {
            modelThreads = cached
            if cached != threads || !loaded || failure != nil {
                threads = cached
                failure = nil
                loaded = true
            }
        }
        reload()
        render()
    }

    func didHide() {
        visible = false
        changes = nil
        updateTicker()
        composer?.close()
        // The thread's conversation leaves the window with the pane; the keyboard goes back to
        // the coordinator.
        if let target, let pane = model.activeProjectThreadPane(in: target.id), model.activePane == pane,
           let coordinator = model.coordinatorPane(in: target.id) {
            model.focusPane(coordinator)
        }
    }

    func focusContent() {
        if !detail.isHidden, let target, let pane = model.activeProjectThreadPane(in: target.id) {
            model.focusPane(pane)
            return
        }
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
        if callbacks.activeThread(target.id) != shownActive || detail.shownPane != openPane {
            render()
        } else if changes.contains(.activity), detail.isHidden {
            // Rows are updated in place, and only those whose thread changed.
            render()
        }
    }

    private func updateTicker() {
        let runs = visible && detail.isHidden && liveThreads.contains { $0.status == .working }
        guard runs != (ticker != nil) else { return }
        ticker?.invalidate()
        ticker = nil
        guard runs else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                self.tick()
            }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func tick() {
        guard view.window?.occlusionState.contains(.visible) == true else { return }
        for row in rows { row.updateElapsed() }
        ticks += 1
        if ticks % Self.stepInterval == 0 { reloader.request() }
    }

    // MARK: Loading

    func reload() {
        guard target != nil else { return }
        showsBusy = true
        reloader.request()
    }

    private func load() async {
        guard let target else { return }
        guard let server = model.state.repositoryServer(target.id), model.connections[server]?.main != nil else {
            failure = loaded ? nil : "Connecting…"
            render()
            return
        }
        let busy = showsBusy
        showsBusy = false
        if busy { setBusy(true) }
        defer { if busy { setBusy(false) } }
        do {
            // The model keeps the threads and reads only what changed in them.
            try await model.refreshProjects(on: server).value
            guard self.target == target else { return }
            threads = model.projectThreads[target.id] ?? []
            modelThreads = threads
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

    /// Shows the archived threads, or the others again.
    func toggleArchived() {
        showsArchived.toggle()
        render()
    }

    func toggle(_ group: ProjectThreadGroup) {
        if collapsed.contains(group) { collapsed.remove(group) } else { collapsed.insert(group) }
        render()
    }

    // MARK: Rendering

    /// `threads`, each as its agent is now.
    private var liveThreads: [ProjectThread] {
        guard let connection else { return threads }
        return threads.map { $0.live(connection.agent($0.id)) }
    }

    private var connection: ServerConnection? {
        target.flatMap { model.state.repositoryServer($0.id) }.flatMap { model.connections[$0] }
    }

    private func entry(_ thread: ProjectThread, connection: ServerConnection?) -> ProjectThreadRow.Entry {
        ProjectThreadRow.Entry(thread: thread, lane: ProjectThreadPresentation.lane(thread, repositoryName: callbacks.repositoryName),
                               subtasks: ActivityCardData.subtasks(of: connection?.agent(thread.id)))
    }

    /// The threads the list shows now, whatever is collapsed.
    var shownThreads: [ProjectThread] {
        ProjectThreadPresentation.filter(liveThreads, archived: showsArchived, query: query)
    }

    /// The rows shown now.
    var rows: [ProjectThreadRow] { stack.arrangedSubviews.compactMap { $0 as? ProjectThreadRow } }
    private var headers: [ProjectThreadGroupHeader] { stack.arrangedSubviews.compactMap { $0 as? ProjectThreadGroupHeader } }
    var groupTitles: [String] { headers.map(\.title) }
    var messageText: String { message.isHidden ? "" : message.text }
    /// Whether a thread's conversation shows in place of the list.
    var showsThread: Bool { !detail.isHidden }

    /// The pane of the thread open in this project.
    private var openPane: PaneId? { target.flatMap { model.activeProjectThreadPane(in: $0.id) } }
    private var openThread: ProjectThread? {
        guard let target, let session = callbacks.activeThread(target.id) else { return nil }
        return liveThreads.first { $0.id == session }
    }

    private func render() {
        let theme = model.theme
        shownActive = target.flatMap { callbacks.activeThread($0.id) }
        archiveButton?.isOn = showsArchived
        defer { updateTicker() }
        if renderThread() { return }
        let archivedCount = threads.filter(\.archived).count
        footer.title = !loaded || threads.isEmpty ? "Threads"
            : showsArchived ? "\(archivedCount) archived" : ProjectThreadPresentation.count(threads.count - archivedCount)
        addButton?.isEnabled = target != nil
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
        let shown = shownThreads
        if shown.isEmpty {
            show([])
            if showsArchived {
                showPlaceholder(query.isEmpty ? "No archived threads." : "No archived threads match.",
                                detail: "Threads you archive wait here.", icon: .inbox)
            } else if threads.allSatisfy(\.archived) {
                showPlaceholder("No threads yet.",
                                detail: "Ask the coordinator to work on something and its threads will show up here.",
                                icon: .conversation)
            } else {
                showPlaceholder("No threads match.", detail: "Try another search.", icon: .search)
            }
            return
        }
        message.isHidden = true
        scroll.isHidden = false
        let sections: [(title: String, group: ProjectThreadGroup?, threads: [ProjectThread])] = showsArchived
            ? [("Archived", nil, shown)]
            : ProjectThreadPresentation.groups(shown).map { ($0.group.title, $0.group, $0.threads) }
        // Rows and headers already shown stay, so a change never takes one from under the pointer.
        let oldRows = Dictionary(rows.map { ($0.thread.id, $0) }, uniquingKeysWith: { first, _ in first })
        let oldHeaders = Dictionary(headers.map { ($0.title, $0) }, uniquingKeysWith: { first, _ in first })
        let connection = connection
        var views: [NSView] = []
        for section in sections {
            let header = oldHeaders[section.title] ?? ProjectThreadGroupHeader(title: section.title, theme: theme)
            header.count = section.threads.count
            let isCollapsed = section.group.map(collapsed.contains) ?? false
            header.isCollapsed = isCollapsed
            header.onClick = section.group.map { group in { [weak self] in self?.toggle(group) } }
            views.append(header)
            guard !isCollapsed else { continue }
            for thread in section.threads {
                let entry = entry(thread, connection: connection)
                let row = oldRows[thread.id] ?? ProjectThreadRow(entry: entry, theme: theme)
                row.entry = entry
                row.updateElapsed()
                row.isSelected = thread.id == shownActive
                row.onClick = { [weak self] in self?.open(thread) }
                row.menuProvider = { [weak self] in self?.menu(for: thread) }
                views.append(row)
            }
        }
        show(views)
    }

    /// Makes `views` the list, leaving it alone when it already is.
    private func show(_ views: [NSView]) {
        guard stack.arrangedSubviews != views else { return }
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for view in views {
            if view is ProjectThreadGroupHeader, let last = stack.arrangedSubviews.last { stack.setCustomSpacing(10, after: last) }
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(stack.edgeInsets.left + stack.edgeInsets.right)).isActive = true
        }
    }

    /// Shows the open thread's conversation in place of the list; false when none is open.
    private func renderThread() -> Bool {
        // A thread a plugin shows in its own window stays there until it hands it back.
        guard visible, let pane = openPane, !model.isPaneFloating(pane), let controller = model.controller(for: pane) else {
            detail.show(nil, pane: nil)
            detail.isHidden = true
            header.threadTitle = nil
            setListHidden(false)
            return false
        }
        let title = openThread?.title ?? model.state.pane(pane)?.title ?? "Thread"
        header.threadTitle = title.isEmpty ? "Untitled thread" : title
        detail.show(controller.view, pane: pane)
        detail.isHidden = false
        setListHidden(true)
        return true
    }

    private func setListHidden(_ hidden: Bool) {
        for view in [top, footer] as [NSView] { view.isHidden = hidden }
        if hidden {
            scroll.isHidden = true
            message.isHidden = true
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

    private func startNow(_ thread: ProjectThread) {
        guard let target, let client = model.sideClient(for: target.id) else { return }
        Task { @MainActor [weak self] in
            do { _ = try await client.projectRequest(.startThread(project: target.id, thread: thread.id)) }
            catch { self?.toast("Couldn't start the thread: \(ProjectFormat.error(error))") }
        }
    }

    private func open(_ thread: ProjectThread) {
        guard let target, thread.phase != .queued else { return }
        callbacks.openThread(thread, target.id)
        render()
    }

    /// Back to the list; the thread keeps its conversation on the server.
    private func closeThread() {
        guard let target else { return }
        model.closeProjectThread(in: target.id)
        render()
    }

    func menu(for thread: ProjectThread) -> NSMenu {
        let menu = NSMenu()
        // Its conversation doesn't exist yet.
        if thread.phase == .queued {
            menu.addItem(ActionMenuItem("Start Now") { [weak self] in self?.startNow(thread) })
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem("Delete Thread") { [weak self] in self?.delete(thread) })
            return menu
        }
        menu.addItem(ActionMenuItem("Open Thread") { [weak self] in self?.open(thread) })
        let running = thread.status == .working || thread.status == .waiting || thread.phase != nil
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
                message: thread.phase == .queued ? "It never starts." : "Its conversation is removed for good.\(worktrees)", confirm: "Delete", destructive: true) ?? false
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

/// One thread as a sidebar card shows a pane: its title, how long it has worked and its status;
/// what it waits on, says or does; its model and lane; then the agents and shells it runs.
final class ProjectThreadRow: ProjectRowView {
    /// What a row shows, so an unchanged one is left alone.
    struct Entry: Equatable {
        var thread: ProjectThread
        var lane: String?
        var subtasks: [ActivityCardData.PaneRow.Subtask] = []
    }

    var entry: Entry { didSet { if entry != oldValue { update(subtasksChanged: entry.subtasks != oldValue.subtasks) } } }
    var thread: ProjectThread { entry.thread }
    private let logo = NSImageView()
    private let mark = ProjectStatusMark()
    private let titleLabel = makeLabel("", font: AppFont.bodyMedium)
    private let detailLabel = makeLabel("", font: AppFont.small)
    private let stepLabel = makeLabel("", font: AppFont.small)
    private let metaLabel = makeLabel("", font: AppFont.footnote)
    private let timeLabel = makeLabel("", font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular))
    private let lines = NSStackView()
    private let tasks = NSStackView()
    private(set) var subtaskRows: [SubtaskRowView] = []
    private var bottomToLines: NSLayoutConstraint?
    private var bottomToTasks: NSLayoutConstraint?

    init(entry: Entry, theme: AppTheme) {
        self.entry = entry
        super.init(frame: .zero)
        self.theme = theme
        logo.imageScaling = .scaleProportionallyUpOrDown
        for label in [titleLabel, detailLabel, stepLabel, metaLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        timeLabel.alignment = .right
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        mark.theme = theme
        lines.setViews([detailLabel, stepLabel, metaLabel], in: .top)
        lines.spacing = 2
        tasks.spacing = SidebarCardView.subtaskGap
        for stack in [lines, tasks] {
            stack.orientation = .vertical
            stack.alignment = .leading
        }
        for view in [logo, titleLabel, timeLabel, mark, lines, tasks] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        bottomToLines = lines.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        bottomToTasks = tasks.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        NSLayoutConstraint.activate([
            logo.widthAnchor.constraint(equalToConstant: 16),
            logo.heightAnchor.constraint(equalToConstant: 16),
            logo.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            logo.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: 8),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: timeLabel.leadingAnchor, constant: -8),
            timeLabel.trailingAnchor.constraint(equalTo: mark.leadingAnchor, constant: -6),
            timeLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
            mark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            mark.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            lines.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            lines.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            lines.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            // The elbow starts under the logo's center.
            tasks.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            tasks.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            tasks.topAnchor.constraint(equalTo: lines.bottomAnchor, constant: 5),
        ])
        for label in [detailLabel, stepLabel, metaLabel] {
            label.widthAnchor.constraint(lessThanOrEqualTo: lines.widthAnchor).isActive = true
        }
        update(subtasksChanged: true)
        updateElapsed()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var detailText: String { detailLabel.stringValue }
    var stepText: String { stepLabel.isHidden ? "" : stepLabel.stringValue }
    var metaText: String { metaLabel.stringValue }

    /// How long it has worked, while it works, else how long ago it last changed.
    func updateElapsed(now: Date = Date()) {
        let text: String
        if thread.status == .working, let since = thread.startedAt {
            text = ActivityCardData.elapsedText(now.timeIntervalSince(since))
        } else {
            text = ProjectThreadPresentation.age(thread, now: now) ?? ""
        }
        if timeLabel.stringValue != text { timeLabel.stringValue = text }
        for row in subtaskRows {
            if let since = row.since { row.elapsed = ActivityCardData.elapsedText(now.timeIntervalSince(since)) }
        }
    }

    private func update(subtasksChanged: Bool) {
        titleLabel.stringValue = thread.title.isEmpty ? "Untitled thread" : thread.title
        mark.state = ProjectThreadPresentation.mark(thread)
        let step = ProjectThreadPresentation.step(thread)
        stepLabel.stringValue = step ?? ""
        stepLabel.isHidden = step == nil
        metaLabel.stringValue = ProjectThreadPresentation.meta(thread, lane: entry.lane)
        metaLabel.isHidden = metaLabel.stringValue.isEmpty
        if subtasksChanged {
            for row in subtaskRows { row.removeFromSuperview() }
            subtaskRows = SubtaskRowView.rows(pane: PaneId(uuid: thread.id.uuid), tasks: entry.subtasks)
            for row in subtaskRows {
                row.theme = theme
                row.translatesAutoresizingMaskIntoConstraints = false
                tasks.addArrangedSubview(row)
                row.heightAnchor.constraint(equalToConstant: PaneRowView.height).isActive = true
                row.widthAnchor.constraint(equalTo: tasks.widthAnchor).isActive = true
            }
            tasks.isHidden = subtaskRows.isEmpty
            bottomToTasks?.isActive = false
            bottomToLines?.isActive = false
            (subtaskRows.isEmpty ? bottomToLines : bottomToTasks)?.isActive = true
        }
        setAccessibilityLabel(([titleLabel.stringValue, ProjectThreadPresentation.detail(thread), step ?? "", metaLabel.stringValue]
            + entry.subtasks.map { "Running \($0.title)" }).filter { !$0.isEmpty }.joined(separator: ". "))
        var tip = [thread.title]
        if let note = thread.note, !note.isEmpty { tip.append(note) }
        if let latest = thread.latest { tip.append(latest) }
        if let model = thread.resolvedModel ?? thread.model { tip.append("Model: \(model)") }
        if let reason = thread.routingReason, !reason.isEmpty { tip.append("Route: \(reason)") }
        for lane in thread.lanes {
            tip.append("Lane: \(lane.directory)" + (lane.branch.map { " (\($0)\(lane.base.map { " → \($0)" } ?? ""))" } ?? ""))
        }
        toolTip = tip.joined(separator: "\n")
        themeDidChange()
    }

    override func themeDidChange() {
        super.themeDidChange()
        logo.image = AgentLogo.image(for: thread.provider.activityProvider, size: 16, theme: theme)
        titleLabel.textColor = theme.fg
        stepLabel.textColor = theme.fgDim
        metaLabel.textColor = theme.fgDim
        timeLabel.textColor = theme.fgDim
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributed = NSMutableAttributedString(string: ProjectThreadPresentation.detail(thread), attributes: [
            .foregroundColor: theme.fgMuted, .font: AppFont.small, .paragraphStyle: paragraph,
        ])
        if let state = ProjectThreadPresentation.state(thread) {
            let color = ProjectThreadPresentation.mark(thread) == .failed ? theme.danger : theme.warning
            attributed.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: (state as NSString).length))
        }
        detailLabel.attributedStringValue = attributed
    }
}

/// A section's title and count over its threads; clicking it folds them away.
final class ProjectThreadGroupHeader: HoverView {
    let title: String
    var onClick: (() -> Void)? { didSet { chevron.isHidden = onClick == nil } }
    var isCollapsed = false { didSet { themeDidChange() } }
    private let chevron = NSImageView()
    private let titleLabel: NSTextField
    private let countLabel = makeLabel("0", font: AppFont.footnote)
    var count = 0 {
        didSet {
            guard count != oldValue else { return }
            countLabel.stringValue = "\(count)"
            setAccessibilityLabel("\(title), \(count)")
        }
    }

    init(title: String, theme: AppTheme) {
        self.title = title
        titleLabel = makeLabel(title, font: AppFont.footnoteMedium)
        super.init(frame: .zero)
        self.theme = theme
        translatesAutoresizingMaskIntoConstraints = false
        chevron.isHidden = true
        let row = NSStackView(views: [titleLabel, countLabel, chevron])
        row.orientation = .horizontal
        row.spacing = 5
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 10),
            chevron.heightAnchor.constraint(equalToConstant: 10),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        themeDidChange()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?()
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return onClick != nil
    }

    override func hoverDidChange() { themeDidChange() }

    override func themeDidChange() {
        titleLabel.textColor = isHovered && onClick != nil ? theme.fg : theme.fgMuted
        countLabel.textColor = theme.fgDim
        // The chevron shows on hover, or while folded, as the left sidebar's groups do.
        chevron.image = (isCollapsed ? AppIcon.chevronRight : AppIcon.chevronDown).image(size: 10, color: theme.fgMuted)
        chevron.alphaValue = isHovered || isCollapsed ? 1 : 0
    }
}

/// The Threads pane's top row, as a pane card's header: the pane's name, or with a thread open the
/// way back, the thread's title and its actions.
final class ProjectThreadsHeader: ThemedView {
    var onBack: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?
    /// The open thread's title, or `nil` for the list.
    var threadTitle: String? {
        didSet {
            guard threadTitle != oldValue else { return }
            titleLabel.stringValue = threadTitle ?? "Threads"
            for view in [back, more] { view.isHidden = threadTitle == nil }
            glyph.isHidden = threadTitle != nil
            needsLayout = true
        }
    }
    /// The right sidebar's toggle while that sidebar is closed.
    var trailingView: NSView? {
        didSet {
            guard trailingView !== oldValue else { return }
            if let oldValue, oldValue.superview === self { oldValue.removeFromSuperview() }
            if let trailingView { addSubview(trailingView) }
            needsLayout = true
        }
    }

    private let back = ChromeButton(AppIcon.chevronLeft, label: "Back to Threads")
    private let more = ChromeButton(AppIcon.ellipsis, label: "Thread Actions")
    private let glyph = NSImageView()
    private let titleLabel = makeLabel("Threads", font: AppFont.header)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = true
        glyph.imageScaling = .scaleProportionallyDown
        back.isHidden = true
        more.isHidden = true
        back.onPress = { [weak self] _ in self?.onBack?() }
        more.onPress = { [weak self] button in
            guard let menu = self?.menuProvider?() else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 4), in: button)
        }
        for view in [back, glyph, titleLabel, more] as [NSView] { addSubview(view) }
        heightAnchor.constraint(equalToConstant: Metrics.headerHeight).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func themeDidChange() {
        titleLabel.textColor = theme.fg
        glyph.image = AppIcon.conversation.image(size: Metrics.glyph)
        glyph.contentTintColor = theme.fgMuted
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        let side = ChromeButton.side
        var right = bounds.width - Metrics.gutter
        if let trailingView {
            let size = trailingView.intrinsicContentSize
            right -= size.width
            trailingView.frame = CGRect(x: right, y: ((height - size.height) / 2).rounded(), width: size.width, height: size.height)
            right -= Metrics.controlGap
        }
        if !more.isHidden {
            right -= side
            more.frame = CGRect(x: right, y: ((height - side) / 2).rounded(), width: side, height: side)
            right -= Metrics.controlGap
        }
        var x = Metrics.gutter
        if back.isHidden {
            glyph.frame = CGRect(x: x, y: (height - Metrics.glyph) / 2, width: Metrics.glyph, height: Metrics.glyph)
            x += Metrics.glyph + Metrics.controlGap
        } else {
            back.frame = CGRect(x: x, y: ((height - side) / 2).rounded(), width: side, height: side)
            x += side + Metrics.controlGap
        }
        let labelHeight = titleLabel.intrinsicContentSize.height
        titleLabel.frame = CGRect(x: x, y: ((height - labelHeight) / 2).rounded(), width: max(right - x, 0), height: labelHeight)
    }
}

/// A thread's conversation in the Threads pane: its agent pane's content, inset as a pane card's.
final class ProjectThreadDetailView: ThemedView {
    /// The pane whose content shows.
    private(set) var shownPane: PaneId?
    private weak var content: NSView?

    override var isFlipped: Bool { true }

    /// Shows `view`, the pane `pane`'s content.
    func show(_ view: NSView?, pane: PaneId?) {
        shownPane = pane
        if content !== view {
            if let content, content.superview === self { content.removeFromSuperview() }
            content = view
        }
        if let view, view.superview !== self {
            addSubview(view)
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        guard let content, content.superview === self else { return }
        let area = bounds.insetBy(dx: Metrics.gutter, dy: Metrics.gutter)
        content.frame = area.width > 0 && area.height > 0 ? area : CGRect(x: Metrics.gutter, y: Metrics.gutter, width: 0, height: 0)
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
