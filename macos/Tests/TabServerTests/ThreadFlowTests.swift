import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

/// Threads that wait for others, are checked and merged by Tab, and what their coordinator hears of it,
/// against a whole server with real repositories and scripted agents.
final class ThreadFlowTests: XCTestCase {
    // MARK: Checks and merging

    func testACheckedThreadIsSentBackThenMergedAndReportedOnce() async throws {
        let f = try FlowFixture()
        let thread = try f.create("Export", worktree: "export", check: "echo checking; test -f passes || { echo no passes file; exit 3; }", merges: true)
        try f.commit(in: f.directory(thread), file: "export.txt", "done\n")
        f.finish(thread, "Exported")
        // The agent, not the coordinator, hears that the check failed, with its output.
        try await f.until("the thread to be sent back") { f.sent(thread).count == 2 }
        XCTAssertTrue(f.sent(thread)[1].contains("failed with exit status 3"), f.sent(thread)[1])
        XCTAssertTrue(f.sent(thread)[1].contains("no passes file"))
        XCTAssertEqual(f.sent(f.coordinator), [])

        // Main moves on; the check runs on both together.
        try f.commit(in: f.repository.directory.rawValue, file: "other.txt", "main\n")
        let directory = f.directory(thread)
        try f.commit(in: directory, file: "passes", "")
        f.finish(thread, "Now it passes")
        try await f.until("the report") { !f.sent(f.coordinator).isEmpty }
        let report = f.sent(f.coordinator)[0]
        XCTAssertTrue(report.contains("finished; its check passed; Tab merged export into main."), report)
        XCTAssertTrue(report.contains("Now it passes"))
        XCTAssertFalse(report.contains("tab thread merge"), "nothing is left to merge")
        for file in ["export.txt", "passes", "other.txt"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.repository.directory.rawValue + "/" + file), file)
        }
        try await f.until("the worktree to go") { !FileManager.default.fileExists(atPath: directory) }
        try await f.until("the thread to be put away") { try f.listed(thread)?.archived == true }
        XCTAssertEqual(f.sent(f.coordinator).count, 1, "one wake for the whole task")
    }

    func testAThreadIsSentBackAFewTimesThenItsParentDecides() async throws {
        let f = try FlowFixture()
        let thread = try f.create("Hopeless", worktree: "hopeless", check: "exit 1", merges: true)
        try f.commit(in: f.directory(thread), file: "a.txt", "a\n")
        for round in 1 ... AgentSessions.maxSendBacks + 1 {
            f.finish(thread, "Try \(round)")
            if round <= AgentSessions.maxSendBacks {
                try await f.until("round \(round)") { f.sent(thread).count == round + 1 }
            }
        }
        try await f.until("the report") { !f.sent(f.coordinator).isEmpty }
        XCTAssertTrue(f.sent(f.coordinator)[0].contains("finished, but its check fails"), f.sent(f.coordinator)[0])
        XCTAssertEqual(f.sent(thread).count, AgentSessions.maxSendBacks + 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.directory(thread)), "unmerged work stays")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.repository.directory.rawValue + "/a.txt"))
    }

    func testUncommittedWorkAndConflictsGoBackToTheThread() async throws {
        let f = try FlowFixture()
        let thread = try f.create("Edit", worktree: "edit", merges: true)
        let directory = f.directory(thread)
        try "mine\n".write(toFile: directory + "/README.md", atomically: true, encoding: .utf8)
        f.finish(thread, "Edited")
        try await f.until("the commit request") { f.sent(thread).count == 2 }
        XCTAssertTrue(f.sent(thread)[1].contains("1 uncommitted change"), f.sent(thread)[1])

        try f.commit(in: directory, file: "README.md", "mine\n")
        try f.commit(in: f.repository.directory.rawValue, file: "README.md", "theirs\n")
        f.finish(thread, "Committed")
        try await f.until("the conflict") { f.sent(thread).count == 3 }
        XCTAssertTrue(f.sent(thread)[2].contains("conflicts in README.md"), f.sent(thread)[2])
        XCTAssertEqual(try GitTestRepo.git(directory, "status", "--porcelain"), "", "the lane is left as it was")
        XCTAssertEqual(f.sent(f.coordinator), [])
    }

    func testAMessageDuringACheckEndsItAndCountsInstead() async throws {
        let f = try FlowFixture()
        let thread = try f.create("Slow", worktree: "slow", check: "touch ../started; sleep 60")
        f.finish(thread, "First")
        try await f.until("the check") { try f.listed(thread)?.phase == .checking }
        XCTAssertEqual(try f.errorCode(.mergeThread(project: f.project.id, thread: thread, clean: true)), .badRequest)
        _ = try f.request(.sendThread(project: f.project.id, thread: thread, prompt: "Wait, also this", profile: nil, provider: nil,
                                      providerID: nil, model: nil, effort: nil, excludeProviders: nil))
        XCTAssertNil(try f.listed(thread)?.phase)
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(f.sent(thread).count, 2, "the check that was overtaken says nothing")
        XCTAssertEqual(f.sent(f.coordinator), [])
    }

    func testStoppingAThreadWhileItIsCheckedEndsTheCheck() async throws {
        let f = try FlowFixture()
        let thread = try f.create("Slow", worktree: "slow", check: "sleep 60")
        f.finish(thread, "Done")
        try await f.until("the check") { try f.listed(thread)?.phase == .checking }
        _ = try await f.agents.handle(.stop(session: thread, descendants: false))
        try await f.until("the report") { !f.sent(f.coordinator).isEmpty }
        XCTAssertTrue(f.sent(f.coordinator)[0].contains("its check was stopped"), f.sent(f.coordinator)[0])
    }

    // MARK: Following

    func testAChainRunsInOneLaneAndWakesTheCoordinatorOnce() async throws {
        let f = try FlowFixture()
        let first = try f.create("Build", worktree: "feature")
        let second = try f.create("Review", after: [first])
        let third = try f.create("Fix", after: [second], merges: true)
        XCTAssertEqual(try f.listed(second)?.phase, .queued)
        XCTAssertEqual(try f.listed(second)?.latest, "After Build")
        XCTAssertEqual(try f.listed(third)?.latest, "After Review")
        let directory = f.directory(first)
        try f.commit(in: directory, file: "feature.txt", "x\n")
        f.finish(first, "The parser is in feature.txt:12")

        try await f.until("the review to start") { f.sent(second).count == 1 }
        let told = f.sent(second)[0]
        XCTAssertTrue(told.hasPrefix("Review\n"), told)
        XCTAssertTrue(told.contains("The parser is in feature.txt:12"), "it is told what the first one found")
        XCTAssertTrue(told.contains("1 commit changing 1 file (feature.txt)"), told)
        XCTAssertEqual(f.directory(second), directory, "it goes on in the same lane")
        XCTAssertEqual(try f.listed(first)?.archived, true)

        f.finish(second, "Looks right")
        try await f.until("the fix to start") { f.sent(third).count == 1 }
        XCTAssertEqual(f.sent(f.coordinator), [], "nobody woke the coordinator in between")
        f.finish(third, "All done")
        try await f.until("the report") { !f.sent(f.coordinator).isEmpty }
        XCTAssertTrue(f.sent(f.coordinator)[0].contains("Tab merged"), f.sent(f.coordinator)[0])
        try await f.until("the lane to go") { !FileManager.default.fileExists(atPath: directory) }
        XCTAssertEqual(f.sent(f.coordinator).count, 1)
    }

    func testAFailedStepHoldsWhatFollowsUntilItIsDone() async throws {
        let f = try FlowFixture()
        let first = try f.create("Build", worktree: "feature")
        let other = try f.create("Look", worktree: nil)
        let second = try f.create("Ship", worktree: "ship", after: [first, other])
        f.finish(other, "Looked")
        f.emit(first, .turnFailed(AgentTurnFailure(kind: .unknown, message: "Compiler exploded")))
        f.emit(first, .status(.idle))
        try await f.until("the failure") { f.sent(f.coordinator).contains { $0.contains("Compiler exploded") } }
        let failure = try XCTUnwrap(f.sent(f.coordinator).first { $0.contains("Compiler exploded") })
        XCTAssertTrue(failure.contains("\"Ship\""), "it is told what waits: \(failure)")
        try await f.until("it to be held") { try f.listed(second)?.latest == "Held: \"Build\" didn't finish" }
        XCTAssertEqual(f.sent(second), [])

        _ = try f.request(.sendThread(project: f.project.id, thread: first, prompt: "Again", profile: nil, provider: nil,
                                      providerID: nil, model: nil, effort: nil, excludeProviders: nil))
        f.finish(first, "Built")
        try await f.until("it to start") { f.sent(second).count == 1 }
        XCTAssertTrue(f.sent(second)[0].contains("Looked") && f.sent(second)[0].contains("Built"))
    }

    func testQueuedThreadsSurviveARestartAndStartOnce() async throws {
        let f = try FlowFixture()
        let first = try f.create("Build", worktree: "feature")
        let second = try f.create("Ship", worktree: "ship", after: [first])
        // Stopped, so the restart leaves it alone.
        _ = try await f.agents.handle(.stop(session: first, descendants: false))
        try await f.until("it to be held") { try f.listed(second)?.latest?.hasPrefix("Held") == true }
        try f.restart()
        XCTAssertEqual(try f.listed(second)?.phase, .queued)
        _ = try f.request(.sendThread(project: f.project.id, thread: first, prompt: "Go on", profile: nil, provider: nil,
                                      providerID: nil, model: nil, effort: nil, excludeProviders: nil))
        f.finish(first, "Built")
        try await f.until("the second to start") { f.sent(second).count == 1 }
        f.server.server.advanceQueuedThreads()
        XCTAssertEqual(f.sent(second).count, 1)
        XCTAssertTrue(f.server.server.queuedThreads.isEmpty)
    }

    func testAGroupDoesntWaitForAMemberThatWontStart() async throws {
        let f = try FlowFixture()
        let first = try f.create("One", group: "wave", size: 3)
        let second = try f.create("Two", group: "wave", size: 3)
        _ = try f.create("Three", after: [second], group: "wave", size: 3)
        f.finish(first, "One is fine")
        f.emit(second, .turnFailed(AgentTurnFailure(kind: .unknown, message: "Broke")))
        f.emit(second, .status(.idle))
        try await f.until("the digest") { f.sent(f.coordinator).contains { $0.contains("Thread group \"wave\" settled (1/2 finished, 1 failed)") } }
        XCTAssertTrue(f.sent(f.coordinator)[0].contains("\"Three\""), "it says what is held: \(f.sent(f.coordinator)[0])")
    }

    func testQueuedThreadsStartEarlyOrGoOnRequest() async throws {
        let f = try FlowFixture()
        let first = try f.create("Build", worktree: "feature")
        let early = try f.create("Docs", worktree: "docs", after: [first])
        let dropped = try f.create("Extra", worktree: "extra", after: [first])
        XCTAssertEqual(try f.errorCode(.sendThread(project: f.project.id, thread: early, prompt: "Hi", profile: nil, provider: nil,
                                                   providerID: nil, model: nil, effort: nil, excludeProviders: nil)), .badRequest)
        _ = try f.request(.startThread(project: f.project.id, thread: early))
        XCTAssertEqual(f.sent(early).count, 1)
        _ = try f.request(.deleteThread(project: f.project.id, thread: dropped, force: false))
        f.finish(first, "Built")
        try await f.until("the report") { f.sent(f.coordinator).count == 1 }
        XCTAssertEqual(f.sent(early).count, 1)
        XCTAssertEqual(f.sent(dropped), [])
        XCTAssertNil(try f.listed(dropped))
    }

    func testWhatCantWorkIsRefusedWhenItIsQueued() async throws {
        let f = try FlowFixture()
        let merging = try f.create("Build", worktree: "feature", merges: true)
        let plain = try f.create("Plan", worktree: "plan")
        _ = try f.create("Next", after: [plain])
        func code(_ thread: ProjectThreadCreate, caller: SessionId? = nil) -> ErrorCode? {
            do { _ = try f.server.server.project(.createThread(thread), caller: caller ?? f.coordinator); return nil }
            catch { return (error as? ServiceError)?.code }
        }
        let id = f.project.id
        XCTAssertEqual(code(.init(project: id, prompt: "x", provider: .claude, after: [SessionId()])), .badRequest, "no such thread")
        XCTAssertEqual(code(.init(project: id, prompt: "x", provider: .claude, after: [merging], mergesWhenDone: true)), .badRequest, "its lane is gone by then")
        XCTAssertEqual(code(.init(project: id, prompt: "x", provider: .claude, after: [plain])), .badRequest, "two in one lane at once")
        XCTAssertEqual(code(.init(project: id, prompt: "x", provider: .claude, worktree: "plan", after: [merging])), .badRequest, "the branch exists")
        XCTAssertEqual(code(.init(project: id, prompt: "x", provider: .claude, worktree: "own", after: [plain]), caller: plain), .badRequest,
                       "it would wait for its own parent")
    }

    // MARK: What the coordinator hears

    func testAReportSaysWhereTheLaneAndTheOtherThreadsStand() async throws {
        let f = try FlowFixture()
        let clash = try f.create("Clash", worktree: "clash")
        let busy = try f.create("Busy", worktree: "busy")
        try f.commit(in: f.directory(clash), file: "README.md", "mine\n")
        try f.commit(in: f.repository.directory.rawValue, file: "README.md", "theirs\n")
        f.finish(clash, "Changed the readme")
        try await f.until("the report") { !f.sent(f.coordinator).isEmpty }
        let report = f.sent(f.coordinator)[0]
        XCTAssertTrue(report.contains("1 commit changing 1 file (README.md), conflicts with main in README.md, nothing uncommitted."), report)
        XCTAssertTrue(report.contains("At work: \"Busy\" (\(SessionName.of(busy)))"), report)
        XCTAssertTrue(report.contains("tab thread merge \(clash) --clean"))
        // The person sees the outcome and the reply, not what is meant for the agent.
        let item = try XCTUnwrap(f.agents.snapshot(f.coordinator)?.items.last(where: \.isAgentReport))
        let note = try XCTUnwrap(AgentAutomaticTurnNote(item))
        XCTAssertEqual(note.title, "Thread “Clash” finished")
        XCTAssertFalse((note.body ?? "").contains("At work"), note.body ?? "")
        XCTAssertTrue((note.body ?? "").contains("Changed the readme"))
    }

    func testAThreadWithoutALaneIsPutAwayOnceItsReportWasUsed() async throws {
        let f = try FlowFixture()
        let used = try f.create("Look it up"), followed = try f.create("Look further")
        f.finish(used, "42")
        try await f.until("the report") { f.sent(f.coordinator).count == 1 }
        XCTAssertEqual(try f.listed(used)?.archived, false, "the coordinator may still go on with it")
        f.finish(f.coordinator, "Noted")
        try await f.until("it to be put away") { try f.listed(used)?.archived == true }

        f.finish(followed, "Half")
        try await f.until("the second report") { f.sent(f.coordinator).count == 2 }
        _ = try await f.agents.handle(.send(session: followed, text: "And the rest?", model: nil), caller: f.coordinator)
        f.finish(f.coordinator, "Asked for more")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try f.listed(followed)?.archived, false)
    }

    func testAfterACompactionTheCoordinatorIsToldWhereItsThreadsStand() async throws {
        let f = try FlowFixture()
        _ = try f.create("Busy", worktree: "busy")
        _ = try await f.agents.handle(.send(session: f.coordinator, text: "Hello", model: nil))
        f.emit(f.coordinator, .item(AgentChatItem(id: "c", kind: .tool, text: "Context compacted",
                                                  workContext: .init(itemType: "compaction", sourceStatus: "completed"))))
        f.finish(f.coordinator, "Hi")
        try await f.until("the turn to end") { f.agents.snapshot(f.coordinator)?.status == .idle }
        for text in ["What now?", "And then?"] {
            _ = try await f.agents.handle(.send(session: f.coordinator, text: text, model: nil))
            f.finish(f.coordinator, "Waiting")
            try await f.until("the turn to end") { f.agents.snapshot(f.coordinator)?.status == .idle }
        }
        let sent = f.sent(f.coordinator)
        XCTAssertTrue(sent[1].contains("Your context was compacted") && sent[1].contains("At work: \"Busy\""), sent[1])
        XCTAssertFalse(sent[2].contains("compacted"), "once is enough")
    }

    func testAHandOverKeepsTheUsersWords() {
        var old = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude)
        func said(_ text: String, type: String? = nil) {
            old.items.append(AgentChatItem(kind: .user, text: text, workContext: type.map { .init(itemType: $0) }))
        }
        said("Too old " + String(repeating: "x", count: 1900))
        for index in 0 ..< 4 { said("Decision \(index) " + String(repeating: "y", count: 1900)) }
        said("Thread report", type: AgentChatItem.agentReportType)
        said(AgentSessions.flushPromptOpening + " 300k tokens")
        said("Never touch billing\nwithout asking")
        old.items.append(AgentChatItem(kind: .assistant, text: "Understood"))
        let queued = ProjectThread(id: SessionId(), title: "Ship", provider: .claude, status: .idle, latest: "After Build", phase: .queued)
        let text = Server.coordinatorCarryoverSummary(old: old, threads: [queued])
        XCTAssertTrue(text.contains("> Never touch billing\n> without asking"), text)
        XCTAssertTrue(text.contains("Decision 3") && !text.contains("Too old"), "the newest that fit")
        XCTAssertFalse(text.contains("Thread report") || text.contains("300k tokens"), "only what the user wrote")
        XCTAssertTrue(text.contains("Queued threads") && text.contains("Ship") && text.contains("After Build"))
    }
}

private final class FlowFixture {
    let server: CoreTestServer
    let repository: RepositoryDescriptor
    let project: RepositoryDescriptor
    let coordinator: SessionId
    private var client: CoreTestClient
    private let runtimes = ScriptedAgents()
    var agents: AgentSessions { server.server.agents }

    init() throws {
        server = try CoreTestServer()
        // No provider of this computer's takes part.
        _ = try server.server.agentProviders.write(AgentProviderSettings(providers: []))
        let runtimes = runtimes
        server.server.agents.factory = { _, _, _, emit in runtimes.make(emit) }
        Self.installGit(server)
        client = try server.connect()
        let directory = server.root.appendingPathComponent("repos/api", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try GitTestRepo.initialize(directory.path)
        try "base\n".write(toFile: directory.path + "/README.md", atomically: true, encoding: .utf8)
        try GitTestRepo.git(directory.path, "add", "-A")
        try GitTestRepo.git(directory.path, "commit", "-q", "-m", "Base")
        let descriptor = RepositoryDescriptor(directory: ServerPath(directory.path), name: "api")
        _ = try server.server.mutateRepository(RepositoryIntent(mutation: .create(descriptor)))
        repository = try server.server.catalog.repository(descriptor.id)
        guard case .project(.created(let project, let snapshot)) = try client.request(.project(.create(ProjectCreate(
            name: "Vitruve", coordinatorProvider: .claude, repositories: [ProjectRepositoryLink(repository: descriptor.id)]))))
        else { throw CoreTestError.unexpected("no project") }
        self.project = project
        coordinator = try XCTUnwrap(snapshot.config.coordinatorSession)
    }

    private static func installGit(_ server: CoreTestServer) {
        // The user's own settings could put worktrees anywhere; these stay in the profile.
        let git = GitService(repositories: server.server, events: server.server, lookup: .system,
                             commands: BranchCommandRunner(userFile: server.root.appendingPathComponent("user-settings.json")))
        server.server.install(ServerServices(git: git, worktreeGuard: git.operationGuard))
    }

    func restart() throws {
        try server.restart()
        let runtimes = runtimes
        server.server.agents.factory = { _, _, _, emit in runtimes.make(emit) }
        Self.installGit(server)
        client = try server.connect()
    }

    /// Starts a thread the coordinator asks for; its task is its title.
    func create(_ title: String, worktree: String? = nil, after: [SessionId] = [], check: String? = nil, merges: Bool = false,
                group: String? = nil, size: Int? = nil) throws -> SessionId {
        guard case .thread(let snapshot) = try server.server.project(.createThread(ProjectThreadCreate(
            project: project.id, title: title, prompt: title, provider: .claude, group: group, groupSize: size,
            worktree: worktree, after: after, check: check, mergesWhenDone: merges)), caller: coordinator)
        else { throw CoreTestError.unexpected("no thread") }
        return snapshot.session
    }

    func sent(_ session: SessionId) -> [String] { runtimes.sent(session) }
    func emit(_ session: SessionId, _ event: AgentRuntimeEvent) { runtimes.emit(session, event) }
    func finish(_ session: SessionId, _ reply: String) {
        emit(session, .textDelta(id: UUID().uuidString, text: reply))
        emit(session, .status(.idle))
    }
    func directory(_ thread: SessionId) -> String { agents.lanes(of: thread).first?.directory ?? "" }

    func listed(_ thread: SessionId) throws -> ProjectThread? {
        guard case .threads(let threads) = try request(.listThreads(project: project.id)) else { return nil }
        return threads.first { $0.id == thread }
    }

    func commit(in directory: String, file: String, _ content: String) throws {
        try content.write(toFile: directory + "/" + file, atomically: true, encoding: .utf8)
        try GitTestRepo.git(directory, "add", "-A")
        try GitTestRepo.git(directory, "commit", "-q", "-m", "Change \(file)")
    }

    func request(_ request: ProjectRequest) throws -> ProjectReply {
        guard case .project(let result) = try client.request(.project(request)) else { throw CoreTestError.unexpected("\(request)") }
        return result
    }

    func errorCode(_ request: ProjectRequest) throws -> ErrorCode? {
        guard case .error(let error) = try client.request(.project(request)) else { return nil }
        return error.code
    }

    func until(_ what: String, _ condition: () throws -> Bool) async throws {
        for _ in 0 ..< 1000 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CoreTestError.timeout(what)
    }
}

/// Agents that say what the test has them say.
private final class ScriptedAgents: @unchecked Sendable {
    private let lock = NSLock()
    private var emitters: [SessionId: @Sendable (AgentRuntimeEvent) -> Void] = [:]
    private var texts: [SessionId: [String]] = [:]

    func sent(_ session: SessionId) -> [String] { lock.withLock { texts[session] ?? [] } }
    func emit(_ session: SessionId, _ event: AgentRuntimeEvent) { lock.withLock { emitters[session] }?(event) }
    func make(_ emit: @escaping @Sendable (AgentRuntimeEvent) -> Void) -> any AgentSessionRuntime { Runtime(self, emit) }

    private final class Runtime: AgentSessionRuntime, @unchecked Sendable {
        private let owner: ScriptedAgents
        private let emit: @Sendable (AgentRuntimeEvent) -> Void
        private var session: SessionId?

        init(_ owner: ScriptedAgents, _ emit: @escaping @Sendable (AgentRuntimeEvent) -> Void) { (self.owner, self.emit) = (owner, emit) }
        func prepare(_ launch: AgentLaunch) {
            guard let id = launch.environment["TAB_AGENT_ID"].flatMap(SessionId.init(string:)) else { return }
            owner.lock.withLock {
                session = id
                owner.emitters[id] = emit
            }
        }
        func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
            owner.lock.withLock { if let session { owner.texts[session, default: []].append(text) } }
        }
        func approve(request: String, allow: Bool) async throws {}
        func setAccess(_ mode: AgentAccessMode) async throws {}
        func interrupt() async throws { emit(.status(.idle)) }
        func stop() {}
    }
}
