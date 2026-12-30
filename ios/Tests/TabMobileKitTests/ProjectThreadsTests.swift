import TabCommon
import TabProtocol
import XCTest
@testable import TabMobileKit

/// The project screens follow the desktop's Threads panel and project card rules.
@MainActor
final class ProjectThreadsTests: XCTestCase {
    private func thread(_ title: String, status: AgentChatStatus = .idle, attention: AgentAttention.Reason? = nil,
                        archived: Bool = false, turns: Int = 0, lanes: [ProjectLane] = []) -> ProjectThread {
        ProjectThread(id: SessionId(), title: title, provider: .claude, status: status, attention: attention,
                      turnCount: turns, archived: archived, lanes: lanes)
    }

    private func lane(_ name: String, branch: String? = "feature", base: String? = "main", owned: Bool = true) -> ProjectLane {
        ProjectLane(repository: RepositoryId(), worktree: RepositoryId(), name: name, directory: "/w/\(name)",
                    branch: branch, base: base, owned: owned)
    }

    // MARK: Filters

    func testFiltersSortThreadsAsTheDesktopDoes() {
        let working = thread("Working", status: .working)
        let asking = thread("Asking", attention: .needsInput)
        let finished = thread("Finished", attention: .finished, turns: 2)
        let failed = thread("Failed", status: .failed)
        let archived = thread("Old", archived: true)
        let all = [working, asking, finished, failed, archived]
        func titles(_ filter: ProjectThreadFilter) -> [String] {
            ProjectThreadPresentation.filter(all, filter: filter, query: "").map(\.title)
        }
        XCTAssertEqual(titles(.all), ["Working", "Asking", "Finished", "Failed"])
        XCTAssertEqual(titles(.active), ["Working"])
        // An unread finished reply is done, not waiting on you.
        XCTAssertEqual(titles(.needsYou), ["Asking", "Failed"])
        XCTAssertEqual(titles(.archived), ["Old"])
    }

    func testSearchLooksInTitlesNotesAndLanes() {
        var noted = thread("Export")
        noted.note = "Writing the CSV writer"
        let laned = thread("Other", lanes: [lane("api", branch: "invoice-export")])
        let threads = [noted, laned, thread("Unrelated")]
        XCTAssertEqual(ProjectThreadPresentation.filter(threads, filter: .all, query: " csv ").map(\.title), ["Export"])
        XCTAssertEqual(ProjectThreadPresentation.filter(threads, filter: .all, query: "INVOICE").map(\.title), ["Other"])
    }

    func testMarksAndActionsFollowTheThreadsState() {
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", status: .working)), .working)
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", attention: .needsApproval)), .attention)
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", attention: .failed)), .failed)
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", turns: 1)), .done)
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a")), .none)

        let resting = thread("a", turns: 1, lanes: [lane("api")])
        XCTAssertTrue(ProjectThreadPresentation.mergeable(resting))
        XCTAssertTrue(ProjectThreadPresentation.cleanable(resting))
        // A lane's work merges only while its agent rests.
        let busy = thread("a", status: .working, lanes: [lane("api")])
        XCTAssertFalse(ProjectThreadPresentation.mergeable(busy))
        XCTAssertFalse(ProjectThreadPresentation.cleanable(busy))
        // In place, without a branch of its own, there is nothing to merge or remove.
        let inPlace = thread("a", lanes: [lane("api", branch: nil, base: nil, owned: false)])
        XCTAssertFalse(ProjectThreadPresentation.mergeable(inPlace))
        XCTAssertFalse(ProjectThreadPresentation.cleanable(inPlace))
    }

    func testWhatTabDoesWithAThreadShowsAndHoldsItsLane() {
        var queued = thread("Ship")
        queued.phase = .queued
        queued.latest = "After Build"
        XCTAssertEqual(ProjectThreadPresentation.detail(queued), "Queued · After Build")
        XCTAssertEqual(ProjectThreadPresentation.mark(queued), .none)
        var merging = thread("Build", turns: 1, lanes: [lane("api")])
        XCTAssertTrue(ProjectThreadPresentation.mergeable(merging))
        merging.phase = .merging
        XCTAssertFalse(ProjectThreadPresentation.mergeable(merging))
        XCTAssertFalse(ProjectThreadPresentation.cleanable(merging))
        XCTAssertEqual(ProjectThreadPresentation.mark(merging), .working)
        XCTAssertEqual(ProjectThreadPresentation.detail(merging), "Merging its lane")
    }

    func testLaneLabelNamesBranchAndRepositories() {
        let api = lane("api-wt", branch: "invoice-export")
        let web = lane("web-wt", branch: "invoice-export")
        let names = [api.repository: "api", web.repository: "web"]
        let label = ProjectThreadPresentation.lane(thread("a", lanes: [api, web])) { names[$0] }
        XCTAssertEqual(label, "invoice-export in api, web")
        XCTAssertNil(ProjectThreadPresentation.lane(thread("a")) { _ in nil })
    }

    // MARK: Merging

    func testMergeSummariesSayWhatHappened() {
        let repository = RepositoryId()
        let merged = ProjectMergeOutcome(repository: repository, name: "api", base: "main", result: .merged)
        let upToDate = ProjectMergeOutcome(repository: repository, name: "web", result: .upToDate)
        XCTAssertEqual(ProjectThreadPresentation.mergeSummary([merged, upToDate]).text, "Merged api into main.")
        XCTAssertFalse(ProjectThreadPresentation.mergeSummary([merged]).failed)
        XCTAssertEqual(ProjectThreadPresentation.mergeSummary([upToDate]).text, "Everything in the lane is already merged.")

        let conflict = ProjectMergeOutcome(repository: repository, name: "api", result: .conflicts,
                                           files: ["a.swift", "b.swift", "c.swift", "d.swift"])
        let summary = ProjectThreadPresentation.mergeSummary([merged, conflict])
        XCTAssertEqual(summary.text, "Nothing merged: api conflicts in a.swift, b.swift, c.swift….")
        XCTAssertTrue(summary.failed)

        let blocked = ProjectMergeOutcome(repository: repository, name: "web", result: .blocked, message: "web has uncommitted changes")
        XCTAssertEqual(ProjectThreadPresentation.mergeSummary([blocked]).text, "Nothing merged: web has uncommitted changes.")
    }

    func testLaneStatusReadsInAFewWords() {
        let lane = lane("api")
        XCTAssertEqual(ProjectLanePresentation.summary(ProjectLaneStatus(lane: lane, exists: false)), "Worktree removed")
        XCTAssertEqual(ProjectLanePresentation.summary(ProjectLaneStatus(lane: lane, exists: true)), "No changes")
        XCTAssertEqual(ProjectLanePresentation.summary(ProjectLaneStatus(lane: lane, exists: true, ahead: 2, baseBehind: 30)),
                       "2 ahead · base 30 behind its remote")
        XCTAssertEqual(ProjectLanePresentation.summary(ProjectLaneStatus(lane: lane, exists: true, ahead: 3, behind: 1,
                                                                         changedFiles: 1, uncommitted: 2)),
                       "3 ahead · 1 behind · 1 file changed · 2 uncommitted")
        XCTAssertEqual(ProjectLanePresentation.branches(branch: "feature", base: "main"), "feature → main")
    }

    func testLaneDiffSplitsIntoFiles() {
        let diff = """
        diff --git a/Sources/App.swift b/Sources/App.swift
        index 1..2 100644
        --- a/Sources/App.swift
        +++ b/Sources/App.swift
        @@ -1,2 +1,2 @@
         let a = 1
        -let b = 2
        +let b = 3
        diff --git a/README.md b/README.md
        --- a/README.md
        +++ b/README.md
        @@ -1 +1,2 @@
         # App
        +More
        """
        let files = LaneDiffFile.files(diff)
        XCTAssertEqual(files.map(\.path), ["Sources/App.swift", "README.md"])
        XCTAssertEqual(files.first?.diff.additions, 1)
        XCTAssertEqual(files.first?.diff.deletions, 1)
        XCTAssertEqual(files.last?.diff.rows.first?.kind, .hunk)
        XCTAssertTrue(LaneDiffFile.files("").isEmpty)
    }

    // MARK: New threads

    func testDraftBecomesTheRequestTheDesktopSends() throws {
        let project = ProjectId()
        let repository = RepositoryId()
        var draft = ProjectThreadDraft()
        XCTAssertFalse(draft.canStart)
        draft.prompt = "  Add CSV export\n"
        draft.title = " "
        draft.route = .profile(.deep)
        draft.branch = "ignored-without-a-repository"
        draft.reportToCoordinator = true
        var request = try draft.request(project: project)
        XCTAssertNil(request.title)
        XCTAssertEqual(request.prompt, "Add CSV export")
        XCTAssertEqual(request.profile, .deep)
        XCTAssertEqual(request.repositories, [])
        XCTAssertNil(request.worktree)
        XCTAssertEqual(request.reportToCoordinator, true)

        draft.repository = repository
        draft.branch = "csv-export"
        draft.route = .provider(ProjectProviderChoice(id: "codex-work", kind: .codex, title: "Codex (work)"))
        request = try draft.request(project: project)
        XCTAssertEqual(request.repositories, [repository])
        XCTAssertEqual(request.worktree, "csv-export")
        XCTAssertEqual(request.provider, .codex)
        XCTAssertEqual(request.providerID, "codex-work")
        XCTAssertNil(request.profile)

        draft.branch = "bad..branch"
        XCTAssertFalse(draft.branchIsValid)
        XCTAssertFalse(draft.canStart)
    }

    // MARK: The project's tab and card

    func testThreadsOpenBesideTheCoordinator() throws {
        let project = RepositoryId()
        let coordinatorSession = SessionId()
        let other = Pane(content: .agent(session: SessionId(), provider: .codex))
        let coordinator = Pane(content: .agent(session: coordinatorSession, provider: .claude))
        var board = TabBoard(home: RepositoryId())
        let known: (RepositoryId) -> Bool = { _ in true }
        try TabReducer.apply(.createTab(repository: project, tab: Tab(pane: other), after: nil), to: &board, isKnownRepository: known)
        try TabReducer.apply(.insertPane(coordinator, anchor: other.id, edge: .right), to: &board, isKnownRepository: known)
        let tab = try XCTUnwrap(board.allTabs.first)
        // The coordinator's conversation picks its pane, wherever it is.
        XCTAssertEqual(ProjectPanes(tab, coordinator: coordinatorSession), ProjectPanes.expected(coordinator.id, [other.id]))
        // Without a known coordinator, the first agent pane stands in.
        XCTAssertEqual(ProjectPanes(tab, coordinator: nil).coordinator, other.id)
    }

    func testThreadsLiftTheProjectCardOnlyWhileTheyWorkOrWait() {
        XCTAssertEqual(ServerModel.listedStatus(thread("a", status: .working)), .working)
        XCTAssertEqual(ServerModel.listedStatus(thread("a", attention: .needsInput)), .blocked)
        XCTAssertEqual(ServerModel.listedStatus(thread("a", attention: .finished)), .done)
        // A thread's finished reply shows in its list; the coordinator owns the card's unread reply.
        XCTAssertEqual(ServerModel.liftingThreads([.done, .idle, .background, .working, .blocked]), [.working, .blocked])
    }

    @MainActor
    func testProjectCardsListThreadsAtWorkWaitingOnesFirst() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = PairedServer(id: ServerId(), name: "Mac", hosts: ["mac.local"], port: 7419,
                                  fingerprint: Data(count: 32), device: DeviceId())
        let model = ServerModel(server: server, store: PairedServerStore(directory: directory, tokens: MemoryVault()),
                                clientId: ClientId(), cacheDirectory: directory)
        let project = ProjectId()
        let working = thread("Build", status: .working)
        let waiting = thread("Ask", attention: .needsInput)
        let done = thread("Done", attention: .finished, turns: 2)
        let archived = thread("Old", status: .working, archived: true)
        model.projectThreads[project] = [working, done, waiting, archived]
        let rows = model.threadRows(project)
        XCTAssertEqual(rows.map(\.title), ["Ask", "Build"])
        XCTAssertEqual(rows.map(\.id.uuid), [waiting.id.uuid, working.id.uuid], "each row is its thread")
    }

    func testProjectIconsFallBackToLayers() {
        XCTAssertEqual(ProjectIconCatalog.icon(for: nil), .layers)
        XCTAssertEqual(ProjectIconCatalog.icon(for: AppIcon.brain.rawValue), .brain)
        XCTAssertEqual(ProjectIconCatalog.icon(for: AppIcon.claude.rawValue), .layers)
        XCTAssertEqual(CardPane.Icon.symbol(.brain).mark, .brain)
        XCTAssertEqual(CardPane.Icon.symbol(.brain).artwork, .stroke)
    }

    func testReturningToTheDefaultEffortKeepsTheModel() {
        let project = ProjectId()
        let updates = ProjectModelRules.effortUpdates(project, role: .threads, model: "gpt-5", effort: nil)
        XCTAssertEqual(updates.map(\.clearThreadModel), [true, false])
        XCTAssertEqual(updates.last?.threadModel, "gpt-5")
        XCTAssertEqual(ProjectModelRules.effortUpdates(project, role: .coordinator, model: nil, effort: .high).first?.coordinatorEffort,
                       .high)
    }
}

private extension ProjectPanes {
    static func expected(_ coordinator: PaneId, _ threads: [PaneId]) -> ProjectPanes {
        var panes = ProjectPanes(Tab(pane: Pane(content: .terminal(session: nil))), coordinator: nil)
        panes.coordinator = coordinator
        panes.threads = threads
        return panes
    }
}
