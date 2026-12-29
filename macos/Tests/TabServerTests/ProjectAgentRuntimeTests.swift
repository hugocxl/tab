import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

/// A provider that records what it is launched with and sent, and lets the test speak for it.
private final class ProjectRuntimes: @unchecked Sendable {
    private let lock = NSLock()
    private var emitters: [SessionId: @Sendable (AgentRuntimeEvent) -> Void] = [:]
    private var sentTexts: [(session: SessionId, provider: AgentChatProvider, text: String)] = []
    private var launchList: [(session: SessionId, launch: AgentLaunch)] = []

    func emit(_ session: SessionId, _ event: AgentRuntimeEvent) {
        let emitter = lock.withLock { emitters[session] }
        emitter?(event)
    }
    func sent(to session: SessionId) -> [String] { lock.withLock { sentTexts.filter { $0.session == session }.map(\.text) } }
    func providers(of session: SessionId) -> [AgentChatProvider] {
        lock.withLock { sentTexts.filter { $0.session == session }.map(\.provider) }
    }
    func launches(of session: SessionId) -> [AgentLaunch] {
        lock.withLock { launchList.filter { $0.session == session }.map(\.launch) }
    }

    func make(_ provider: AgentChatProvider, emit: @escaping @Sendable (AgentRuntimeEvent) -> Void) -> any AgentSessionRuntime {
        Runtime(owner: self, provider: provider, emit: emit)
    }

    private final class Runtime: AgentSessionRuntime, @unchecked Sendable {
        let owner: ProjectRuntimes
        let provider: AgentChatProvider
        let emit: @Sendable (AgentRuntimeEvent) -> Void
        private let lock = NSLock()
        private var session: SessionId?

        init(owner: ProjectRuntimes, provider: AgentChatProvider, emit: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
            self.owner = owner
            self.provider = provider
            self.emit = emit
        }
        func prepare(_ launch: AgentLaunch) {
            guard let id = launch.environment["TAB_AGENT_ID"].flatMap(SessionId.init(string:)) else { return }
            lock.withLock { session = id }
            owner.lock.withLock {
                owner.emitters[id] = emit
                owner.launchList.append((id, launch))
            }
        }
        func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
            guard let session = lock.withLock({ session }) else { return }
            owner.lock.withLock { owner.sentTexts.append((session, provider, text)) }
        }
        func approve(request: String, allow: Bool) async throws {}
        func setAccess(_ mode: AgentAccessMode) async throws {}
        func interrupt() async throws { emit(.status(.idle)) }
        func stop() {}
    }
}

final class ProjectAgentRuntimeTests: XCTestCase {
    private func storage() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("proj-rt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func sessions(_ root: URL, _ runtimes: ProjectRuntimes) throws -> AgentSessions {
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                         factory: { provider, _, _, emit in runtimes.make(provider, emit: emit) })
        addTeardownBlock { sessions.shutdown() }
        return sessions
    }

    private func waitUntil(_ timeout: TimeInterval = 10, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out", line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func finish(_ runtimes: ProjectRuntimes, _ session: SessionId, reply: String) {
        runtimes.emit(session, .textDelta(id: "reply-" + UUID().uuidString, text: reply))
        runtimes.emit(session, .status(.idle))
    }

    // MARK: Failover

    /// A turn that failed at a usage limit while its provider carries on ends idle; that must
    /// neither reset the failover count nor forget which providers failed, or failover would
    /// ping-pong forever, and it must never read as finished to the parent.
    func testATurnLevelUsageLimitKeepsFailoverStateAndNeverReportsFinished() async throws {
        let runtimes = ProjectRuntimes()
        let sessions = try sessions(try storage(), runtimes)
        let claudeID = AgentProviderConfig.builtIn(.claude).id
        let codexID = AgentProviderConfig.builtIn(.codex).id
        let calls = LockedBox<[[String]]>([])
        sessions.rateLimitFailover = { _, _, _, failed in
            calls.set(calls.get() + [failed])
            guard !failed.contains(codexID) else { return nil }
            return ModelRouteDecision(provider: .codex, providerID: nil, model: "gpt-5.5", effort: .medium,
                                      profile: .balanced, reason: "failover to Codex")
        }
        let project = RepositoryId()
        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        let child = try await sessions.start(AgentProjectStart(
            project: project, provider: .claude, parent: coordinator.session, caller: coordinator.session,
            autoResume: true, title: "Migrate"))
        _ = try await sessions.handle(.send(session: child.session, text: "Run migration", model: nil), caller: coordinator.session)

        let limit = AgentTurnFailure(kind: .usageLimit, message: "Usage limit reached")
        runtimes.emit(child.session, .turnFailed(limit))
        runtimes.emit(child.session, .status(.idle))
        try await waitUntil { runtimes.sent(to: child.session).count >= 2 }
        XCTAssertEqual(runtimes.providers(of: child.session).last, .codex)
        XCTAssertTrue(runtimes.sent(to: coordinator.session).isEmpty, "the parent hears nothing while failover runs")

        // Codex also hits its limit: the second lookup still knows Claude failed.
        runtimes.emit(child.session, .turnFailed(limit))
        runtimes.emit(child.session, .status(.idle))
        try await waitUntil { calls.get().count >= 2 }
        XCTAssertEqual(calls.get().map { Set($0) }, [[claudeID], [claudeID, codexID]],
                       "failed providers accumulate instead of resetting on a failed idle turn")
        try await waitUntil { !runtimes.sent(to: coordinator.session).isEmpty }
        let state = sessions.queue.sync { sessions.entries[child.session].map { ($0.failoverAttempts, $0.failedLimitProviders) } }
        XCTAssertEqual(state?.0, 1)
        XCTAssertEqual(Set(state?.1 ?? []), [claudeID])
        XCTAssertEqual(runtimes.sent(to: child.session).count, 2, "no third attempt back on an already-failed provider")
        let reports = runtimes.sent(to: coordinator.session)
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports[0].contains("failed: Usage limit reached"), reports[0])
        XCTAssertFalse(reports[0].contains("finished."), reports[0])
    }

    func testAnIdleTurnThatFailedReportsAFailureNotAFinish() {
        var snapshot = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude)
        snapshot.status = .idle
        var turn = AgentChatTurn(userItemID: "u1", startedAt: Date())
        turn.outcome = .failed
        turn.failure = AgentTurnFailure(kind: .usageLimit, message: "Out of credits")
        snapshot.turns = [turn]
        let outcome = try? XCTUnwrap(AgentSessions.reportOutcome(snapshot))
        XCTAssertEqual(outcome?.key, "u1:failed")
        XCTAssertEqual(outcome?.headline, "failed: Out of credits")
        XCTAssertEqual(outcome?.finished, false)
        XCTAssertEqual(outcome?.final, true)
    }

    // MARK: Clear and rewind

    func testClearKeepsTheProjectThreadAcrossARestart() async throws {
        let root = try storage()
        let runtimes = ProjectRuntimes()
        var sessions: AgentSessions? = try self.sessions(root, runtimes)
        let project = RepositoryId()
        let lane = ProjectLane(repository: RepositoryId(), worktree: RepositoryId(), name: "app", directory: root.path,
                               branch: "tab/thread", base: "main", owned: true)
        let coordinator = try await sessions!.start(AgentProjectStart(project: project, provider: .claude))
        let thread = try await sessions!.start(AgentProjectStart(
            project: project, lanes: [lane], provider: .claude, parent: coordinator.session, caller: coordinator.session,
            title: "Lane work", profile: .deep, routingReason: "deep work", group: "wave", groupSize: 2, notify: .onAllDone))
        try sessions!.setThreadArchived(thread.session, in: project, archived: true)
        _ = try await sessions!.handle(.send(session: thread.session, text: "Do it", model: nil))
        finish(runtimes, thread.session, reply: "Done")
        let idle = try await settle(sessions!, thread.session) { $0.status == .idle }
        let archive = SessionId()
        _ = try await sessions!.handle(.clear(session: thread.session, archive: archive, expectedRevision: idle.revision))

        func check(_ sessions: AgentSessions, _ label: String) throws {
            let threads = sessions.projectThreads(project: project)
            XCTAssertFalse(threads.contains { $0.snapshot.session == archive }, "\(label): the archive is history, not a thread")
            let meta = try XCTUnwrap(threads.first { $0.snapshot.session == thread.session }?.meta, label)
            XCTAssertEqual(meta.lanes, [lane], label)
            XCTAssertEqual(meta.group, "wave", label)
            XCTAssertEqual(meta.profile, .deep, label)
            XCTAssertEqual(meta.routingReason, "deep work", label)
            XCTAssertTrue(meta.archived, label)
            XCTAssertEqual(sessions.queue.sync { sessions.entries[thread.session]?.threadGroupSize }, 2, label)
            XCTAssertEqual(sessions.projectId(of: thread.session), project, label)
            XCTAssertEqual(sessions.lanes(of: thread.session), [lane], label)
            XCTAssertNil(sessions.projectId(of: archive), label)
        }
        try check(sessions!, "after clear")
        sessions!.shutdown()
        sessions = nil
        try check(try self.sessions(root, runtimes), "after restart")
    }

    func testRewindKeepsTheProjectThread() async throws {
        let repo = try GitTestRepo(commit: false)
        try repo.write("file.txt", "before\n")
        try repo.commit("initial")
        let storage = try agentStorage()
        let directory = repo.path
        let counter = ScriptCounter()
        let sessions = try AgentSessions(root: storage, repositoryDirectory: { _ in directory }, factory: { _, _, resume, callback in
            ScriptedAgentRuntime(callback, counter: counter) { number, runtime in
                try "turn \(number)\n".write(toFile: directory + "/file.txt", atomically: true, encoding: .utf8)
                runtime.callback(.providerSession(resume ?? "provider"))
                runtime.callback(.providerMessage("message-\(number)"))
                runtime.callback(.item(AgentChatItem(id: "answer-\(number)", kind: .assistant, text: "Answer \(number)")))
                return .idle
            }
        })
        addTeardownBlock { sessions.shutdown() }
        let project = RepositoryId()
        let lane = ProjectLane(repository: RepositoryId(), worktree: RepositoryId(), name: "app", directory: directory,
                               branch: "tab/rewind", base: "main", owned: true)
        let thread = try await sessions.start(AgentProjectStart(project: project, lanes: [lane], provider: .claude,
                                                                profile: .fast, group: "g", groupSize: 3, notify: .onEach))
        try sessions.setThreadArchived(thread.session, in: project, archived: true)
        for number in 1...2 {
            _ = try await sessions.handle(.send(session: thread.session, text: "Message \(number)", model: nil))
            _ = try await settle(sessions, thread.session) { $0.status == .idle && $0.turns?.count == number
                && $0.turns?.last?.checkpointStatus?.state != .capturing }
        }
        let snapshot = try await sessions.handle(.read(session: thread.session))
        let item = try XCTUnwrap(snapshot.items.first { $0.text == "Message 2" })
        let archive = SessionId()
        _ = try await sessions.conversation(.rewind(session: thread.session, at: item.id, archive: archive,
                                                     revision: snapshot.revision, restoreFiles: false, force: false))
        let threads = sessions.projectThreads(project: project)
        XCTAssertEqual(threads.map(\.snapshot.session), [thread.session], "the rewind's archive isn't listed as a thread")
        let meta = try XCTUnwrap(threads.first?.meta)
        XCTAssertEqual(meta.lanes, [lane])
        XCTAssertEqual(meta.group, "g")
        XCTAssertEqual(meta.profile, .fast)
        XCTAssertTrue(meta.archived)
        XCTAssertEqual(sessions.queue.sync { sessions.entries[thread.session]?.threadGroupSize }, 3)
        XCTAssertEqual(sessions.projectId(of: thread.session), project)
        XCTAssertEqual(sessions.lanes(of: thread.session), [lane])
        XCTAssertFalse(sessions.snapshots(project: project).contains { $0.session == archive })
    }

    // MARK: Launch

    func testProjectAgentsLaunchWithTheirProjectID() async throws {
        let runtimes = ProjectRuntimes()
        let sessions = try sessions(try storage(), runtimes)
        let project = RepositoryId()
        let thread = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        let plain = SessionId()
        _ = try await sessions.handle(.create(session: plain, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: thread.session, text: "Go", model: nil))
        _ = try await sessions.handle(.send(session: plain, text: "Go", model: nil))
        XCTAssertEqual(runtimes.launches(of: thread.session).first?.environment["TAB_PROJECT_ID"], project.description)
        XCTAssertNil(runtimes.launches(of: plain).first?.environment["TAB_PROJECT_ID"])
    }

    /// A provider other than Claude or Codex sends launch instructions only for a fresh
    /// session, so one resumed cold after the project changed must hear what changed.
    func testAColdResumedPiThreadGetsTheProjectDeltaButClaudeDoesNot() async throws {
        let root = try storage()
        let runtimes = ProjectRuntimes()
        let fingerprint = LockedBox("v1")
        func open() throws -> AgentSessions {
            let sessions = try self.sessions(root, runtimes)
            // Pi is off by default; this test stands in for it.
            sessions.providers = { _, kind in
                var config = AgentProviderConfig.builtIn(kind)
                config.enabled = true
                return config
            }
            sessions.projectContextUpdate = { _, _ in
                let print = fingerprint.get()
                return (print, "<project-context-updated>\(print)</project-context-updated>")
            }
            return sessions
        }
        var sessions: AgentSessions? = try open()
        let project = RepositoryId()
        let pi = try await sessions!.start(AgentProjectStart(project: project, provider: .pi))
        let claude = try await sessions!.start(AgentProjectStart(project: project, provider: .claude))
        for thread in [pi, claude] {
            _ = try await sessions!.handle(.send(session: thread.session, text: "Turn 1", model: nil))
            runtimes.emit(thread.session, .providerSession("provider-" + thread.session.description))
            finish(runtimes, thread.session, reply: "ok")
            _ = try await settle(sessions!, thread.session) { $0.status == .idle && $0.providerSession != nil }
        }
        XCTAssertEqual(runtimes.sent(to: pi.session), ["Turn 1"], "a fresh session gets the instructions, no delta")
        sessions!.shutdown()
        sessions = nil
        fingerprint.set("v2")
        let reopened = try open()
        for thread in [pi, claude] {
            _ = try await reopened.handle(.send(session: thread.session, text: "Turn 2", model: nil))
        }
        let piTurn = try XCTUnwrap(runtimes.sent(to: pi.session).last)
        XCTAssertTrue(piTurn.contains("<project-context-updated>v2"), piTurn)
        XCTAssertTrue(piTurn.hasSuffix("Turn 2"), piTurn)
        let claudeTurn = try XCTUnwrap(runtimes.sent(to: claude.session).last)
        XCTAssertTrue(claudeTurn.hasSuffix("Turn 2"), claudeTurn)
        XCTAssertFalse(claudeTurn.contains("<project-context-updated>"), "Claude re-reads its instructions on resume")
    }

    // MARK: Fan-in groups

    func testAGroupWaitsForEveryExpectedMemberEvenBeforeTheyStart() async throws {
        let runtimes = ProjectRuntimes()
        let sessions = try sessions(try storage(), runtimes)
        let project = RepositoryId()
        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        func member(_ title: String) async throws -> AgentChatSnapshot {
            let member = try await sessions.start(AgentProjectStart(
                project: project, provider: .claude, parent: coordinator.session, caller: coordinator.session,
                title: title, group: "trio", groupSize: 3, notify: .onAllDone))
            _ = try await sessions.handle(.send(session: member.session, text: "Do \(title)", model: nil),
                                          caller: coordinator.session)
            return member
        }
        let first = try await member("one")
        finish(runtimes, first.session, reply: "Result one")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(runtimes.sent(to: coordinator.session).isEmpty, "two members haven't even started")
        let second = try await member("two")
        finish(runtimes, second.session, reply: "Result two")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(runtimes.sent(to: coordinator.session).isEmpty, "the third member hasn't started")
        let third = try await member("three")
        finish(runtimes, third.session, reply: "Result three")
        try await waitUntil { !runtimes.sent(to: coordinator.session).isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        let digests = runtimes.sent(to: coordinator.session)
        XCTAssertEqual(digests.count, 1)
        XCTAssertTrue(digests[0].contains("settled (3/3 finished)"), digests[0])
        for result in ["Result one", "Result two", "Result three"] { XCTAssertTrue(digests[0].contains(result), result) }
    }

    func testReadingOneMemberNeverWithdrawsTheGroupDigest() throws {
        var inbox = AgentPromptInbox()
        let member = SessionId()
        try inbox.reportGroup(AgentPrompt(text: "digest v1", model: nil, effort: nil, provider: .claude, planMode: false), group: "g")
        try inbox.report(AgentPrompt(text: "member report", model: nil, effort: nil, provider: .claude, planMode: false), on: member)
        XCTAssertTrue(inbox.withdrawReport(on: member), "the member's own report goes")
        XCTAssertFalse(inbox.withdrawReport(on: member), "the group digest stays")
        try inbox.reportGroup(AgentPrompt(text: "digest v2", model: nil, effort: nil, provider: .claude, planMode: false), group: "g")
        XCTAssertEqual(inbox.visible.map(\.text), ["digest v2"], "a newer digest replaces the queued one")
        let id = try XCTUnwrap(inbox.records.first { $0.reportGroup == "g" }?.id)
        XCTAssertTrue(inbox.isReport(id))
    }

    func testOnFailureOrAllDoneWakesEarlyAndCountsTheFailureInTheDigest() async throws {
        let runtimes = ProjectRuntimes()
        let sessions = try sessions(try storage(), runtimes)
        let project = RepositoryId()
        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        var members: [AgentChatSnapshot] = []
        for title in ["broken", "fine"] {
            let member = try await sessions.start(AgentProjectStart(
                project: project, provider: .claude, parent: coordinator.session, caller: coordinator.session,
                title: title, group: "pair", groupSize: 2, notify: .onFailureOrAllDone))
            _ = try await sessions.handle(.send(session: member.session, text: "Do \(title)", model: nil),
                                          caller: coordinator.session)
            members.append(member)
        }
        runtimes.emit(members[0].session, .turnFailed(AgentTurnFailure(kind: .unknown, message: "Compiler exploded")))
        runtimes.emit(members[0].session, .status(.idle))
        try await waitUntil { !runtimes.sent(to: coordinator.session).isEmpty }
        let early = runtimes.sent(to: coordinator.session)
        XCTAssertEqual(early.count, 1)
        XCTAssertTrue(early[0].contains("failed: Compiler exploded"), early[0])
        XCTAssertFalse(early[0].contains("Thread group"), "the group hasn't settled yet")

        // The coordinator is busy with that report when the other member finishes.
        finish(runtimes, members[1].session, reply: "All good")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(runtimes.sent(to: coordinator.session).count, 1)
        runtimes.emit(coordinator.session, .status(.idle))
        try await waitUntil { runtimes.sent(to: coordinator.session).count >= 2 }
        let digest = try XCTUnwrap(runtimes.sent(to: coordinator.session).last)
        XCTAssertTrue(digest.contains("settled (1/2 finished, 1 failed)"), digest)
        XCTAssertTrue(digest.contains("Compiler exploded"), digest)
        XCTAssertTrue(digest.contains("All good"), digest)
        let flags = sessions.queue.sync { members.map { (sessions.entries[$0.session]!.owesReport, sessions.entries[$0.session]!.groupReportedEarly) } }
        XCTAssertTrue(flags.allSatisfy { !$0.0 && !$0.1 }, "the digest closes the wave")
    }

    /// Starts `titles` as one group under `coordinator`, each with its task sent.
    private func group(_ sessions: AgentSessions, _ project: ProjectId, under coordinator: SessionId, size: Int,
                       _ titles: [String]) async throws -> [SessionId] {
        var members: [SessionId] = []
        for title in titles {
            let member = try await sessions.start(AgentProjectStart(
                project: project, provider: .claude, parent: coordinator, caller: coordinator,
                title: title, group: "wave", groupSize: size, notify: .onAllDone))
            _ = try await sessions.handle(.send(session: member.session, text: "Do \(title)", model: nil), caller: coordinator)
            members.append(member.session)
        }
        return members
    }

    func testAFollowUpAfterTheGroupSettledReportsByItself() async throws {
        let runtimes = ProjectRuntimes()
        let sessions = try sessions(try storage(), runtimes)
        let project = RepositoryId()
        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude)).session
        let members = try await group(sessions, project, under: coordinator, size: 2, ["one", "two"])
        for member in members { finish(runtimes, member, reply: "First pass") }
        try await waitUntil { runtimes.sent(to: coordinator).count == 1 }
        runtimes.emit(coordinator, .status(.idle))

        _ = try await sessions.handle(.send(session: members[0], text: "Fix this too", model: nil), caller: coordinator)
        finish(runtimes, members[0], reply: "Fixed that too")
        try await waitUntil { runtimes.sent(to: coordinator).count == 2 }
        XCTAssertTrue(runtimes.sent(to: coordinator).last?.contains("Fixed that too") == true)
    }

    func testAGroupSettlesWithoutAMemberItsCoordinatorStoppedOrDeleted() async throws {
        for deleting in [false, true] {
            let runtimes = ProjectRuntimes()
            let sessions = try sessions(try storage(), runtimes)
            let project = RepositoryId()
            let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude)).session
            let members = try await group(sessions, project, under: coordinator, size: 3, ["one", "two", "three"])
            finish(runtimes, members[0], reply: "Result one")
            finish(runtimes, members[1], reply: "Result two")
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(runtimes.sent(to: coordinator).isEmpty)
            if deleting {
                try await sessions.closeAndDelete(members[2])
            } else {
                _ = try await sessions.handle(.stop(session: members[2], descendants: false), caller: coordinator)
            }
            try await waitUntil { !runtimes.sent(to: coordinator).isEmpty }
            let digest = try XCTUnwrap(runtimes.sent(to: coordinator).first)
            XCTAssertTrue(digest.contains("Result one") && digest.contains("Result two"), digest)
        }
    }

    func testATurnThatLeavesABackgroundCommandRunningIsNotReportedAsFinished() async throws {
        let runtimes = ProjectRuntimes()
        let sessions = try sessions(try storage(), runtimes)
        let project = RepositoryId()
        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude)).session
        let thread = try await sessions.start(AgentProjectStart(
            project: project, provider: .claude, parent: coordinator, caller: coordinator, title: "Work")).session
        _ = try await sessions.handle(.send(session: thread, text: "Work", model: nil), caller: coordinator)
        let shell = AgentSubagent(id: "task-1", description: "make check", agentType: "Shell", background: true)
        runtimes.emit(thread, .subagents([shell]))
        finish(runtimes, thread, reply: "The check is running")
        try await waitUntil { runtimes.sent(to: coordinator).count == 1 }
        let early = runtimes.sent(to: coordinator)[0]
        XCTAssertFalse(early.contains(") finished."), early)
        XCTAssertTrue(early.contains("still running: make check"), early)
        runtimes.emit(coordinator, .status(.idle))

        // The command ends, and the thread with it: now it has finished.
        runtimes.emit(thread, .subagents([]))
        try await waitUntil { runtimes.sent(to: coordinator).count == 2 }
        XCTAssertTrue(runtimes.sent(to: coordinator)[1].contains(") finished."))
    }

    func testAFreshCoordinatorIsHandedEveryOpenThreadAndNoClosedOne() {
        func thread(_ title: String, _ status: AgentChatStatus) -> ProjectThread {
            ProjectThread(id: SessionId(), title: title, provider: .claude, status: status)
        }
        let closed = (1...12).map { thread("Old \($0)", .closed) }
        let open = (1...14).map { thread("Open \($0)", .working) }
        let old = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude)
        let text = Server.coordinatorCarryoverSummary(old: old, threads: closed + open)
        for thread in open { XCTAssertTrue(text.contains(thread.id.description), thread.title) }
        for thread in closed { XCTAssertFalse(text.contains(thread.id.description), thread.title) }
    }

    // MARK: Jobs

    func testAThreadReportsOnlyOnceItsJobEndedAndItReadTheResult() async throws {
        let runtimes = ProjectRuntimes()
        let sessions = try sessions(try storage(), runtimes)
        let project = RepositoryId()
        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude)).session
        let thread = try await sessions.start(AgentProjectStart(
            project: project, provider: .claude, parent: coordinator, caller: coordinator, title: "Work")).session
        _ = try await sessions.handle(.send(session: thread, text: "Work", model: nil), caller: coordinator)
        let job = AgentJob(session: SessionId(), agent: thread, command: "make  check", startedAt: Date(),
                           deadline: Date().addingTimeInterval(60))
        try sessions.startJob(job)
        finish(runtimes, thread, reply: "Waiting for the check")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(runtimes.sent(to: coordinator).isEmpty, "its work isn't done while its job runs")
        XCTAssertEqual(sessions.projectThreads(project: project).first { $0.snapshot.session == thread }?.meta.job, "make check")

        sessions.finishJob(job.session, reason: .exited(2), output: "1 test failed\n\n")
        try await waitUntil { runtimes.sent(to: thread).count == 2 }
        let told = runtimes.sent(to: thread)[1]
        XCTAssertTrue(told.contains("`make check` failed (exit 2)"), told)
        XCTAssertTrue(told.contains("1 test failed"), told)
        XCTAssertTrue(runtimes.sent(to: coordinator).isEmpty)
        finish(runtimes, thread, reply: "One test fails")
        try await waitUntil { runtimes.sent(to: coordinator).count == 1 }
        XCTAssertTrue(runtimes.sent(to: coordinator)[0].contains("One test fails"))
    }

    func testAJobCutOffByARestartIsReportedAndOnePastItsLimitIsEnded() async throws {
        let root = try storage()
        let runtimes = ProjectRuntimes()
        var sessions: AgentSessions? = try self.sessions(root, runtimes)
        let agent = try await sessions!.start(AgentProjectStart(project: RepositoryId(), provider: .claude)).session
        let ended = LockedBox<[SessionId]>([])
        sessions!.endJobTerminal = { ended.set(ended.get() + [$0]) }
        let late = AgentJob(session: SessionId(), agent: agent, command: "sleep 9", startedAt: Date(),
                            deadline: Date().addingTimeInterval(0.05))
        try sessions!.startJob(late)
        try await waitUntil { ended.get() == [late.session] }
        sessions!.finishJob(late.session, reason: .ended, output: "")
        try await waitUntil { runtimes.sent(to: agent).count == 1 }
        XCTAssertTrue(runtimes.sent(to: agent)[0].contains("stopped at its time limit"))
        runtimes.emit(agent, .providerSession("conversation"))
        finish(runtimes, agent, reply: "ok")
        _ = try await settle(sessions!, agent) { $0.status == .idle }

        let cut = AgentJob(session: SessionId(), agent: agent, command: "make", startedAt: Date(),
                           deadline: Date().addingTimeInterval(60))
        try sessions!.startJob(cut)
        sessions!.finishJob(cut.session, reason: .serverStopped, output: "")
        sessions!.shutdown()
        sessions = nil
        let reopened = try self.sessions(root, runtimes)
        reopened.resumeWorkEndedByRestart()
        try await waitUntil { runtimes.sent(to: agent).count == 2 }
        XCTAssertTrue(runtimes.sent(to: agent)[1].contains("cut off because Tab's server stopped"))
        XCTAssertFalse(reopened.hasJobs(agent))
    }

    // MARK: Reparent and delete

    func testReportsQueuedForTheOldCoordinatorAndItsJobsGoToTheNewOne() async throws {
        let runtimes = ProjectRuntimes()
        let sessions = try sessions(try storage(), runtimes)
        let project = RepositoryId()
        let old = try await sessions.start(AgentProjectStart(project: project, provider: .claude)).session
        _ = try await sessions.handle(.send(session: old, text: "Busy", model: nil))
        let thread = try await sessions.start(AgentProjectStart(
            project: project, provider: .claude, parent: old, caller: old, title: "Work")).session
        _ = try await sessions.handle(.send(session: thread, text: "Work", model: nil), caller: old)
        finish(runtimes, thread, reply: "Work done")
        try await waitUntil { sessions.queue.sync { sessions.entries[old]?.inbox.visible.count == 1 } }
        let job = AgentJob(session: SessionId(), agent: old, command: "make", startedAt: Date(),
                           deadline: Date().addingTimeInterval(60))
        try sessions.startJob(job)

        let new = try await sessions.start(AgentProjectStart(project: project, provider: .claude)).session
        sessions.reparentThreads(in: project, from: old, to: new)
        _ = try await sessions.handle(.close(session: old))
        sessions.deliverQueuedReports(new)
        try await waitUntil { runtimes.sent(to: new).count == 1 }
        XCTAssertTrue(runtimes.sent(to: new)[0].contains("Work done"))
        XCTAssertTrue(sessions.hasJobs(new), "the old coordinator closing doesn't end its jobs")
    }

    func testReparentedThreadsReportToTheNewCoordinator() async throws {
        let runtimes = ProjectRuntimes()
        let sessions = try sessions(try storage(), runtimes)
        let project = RepositoryId()
        let old = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        let thread = try await sessions.start(AgentProjectStart(
            project: project, provider: .claude, parent: old.session, caller: old.session, title: "Work"))
        _ = try await sessions.handle(.send(session: thread.session, text: "Work", model: nil), caller: old.session)
        let new = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        sessions.reparentThreads(in: project, from: old.session, to: new.session)
        XCTAssertEqual(sessions.snapshot(thread.session)?.parent, new.session)
        finish(runtimes, thread.session, reply: "Work done")
        try await waitUntil { !runtimes.sent(to: new.session).isEmpty }
        XCTAssertTrue(runtimes.sent(to: new.session)[0].contains("Work done"))
        XCTAssertTrue(runtimes.sent(to: old.session).isEmpty)
    }

    func testCloseAndDeleteRemovesTheThreadAndItsProjectIndex() async throws {
        let root = try storage()
        let runtimes = ProjectRuntimes()
        let sessions = try sessions(root, runtimes)
        let project = RepositoryId()
        let lane = ProjectLane(repository: RepositoryId(), worktree: RepositoryId(), name: "app", directory: root.path)
        let thread = try await sessions.start(AgentProjectStart(project: project, lanes: [lane], provider: .claude))
        XCTAssertEqual(sessions.projectId(of: thread.session), project)
        try await sessions.closeAndDelete(thread.session)
        XCTAssertNil(sessions.snapshot(thread.session))
        XCTAssertNil(sessions.projectId(of: thread.session))
        XCTAssertEqual(sessions.lanes(of: thread.session), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(thread.session.description + ".json").path))
    }

    // MARK: Automatic coordinator rollover

    func testCoordinatorAutoRolloverFlushesMemoryThenRotatesAndRespectsInterrupt() async throws {
        let runtimes = ProjectRuntimes()
        let sessions = try sessions(try storage(), runtimes)
        let project = RepositoryId()
        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        let rotated = LockedBox<[(ProjectId, SessionId, Int)]>([])
        sessions.coordinatorAutoResetThreshold = { p, s in
            p == project && s == coordinator.session ? 200_000 : nil
        }
        sessions.onCoordinatorRollover = { p, s, used in
            var list = rotated.get()
            list.append((p, s, used))
            rotated.set(list)
        }

        // First turn finishes under the threshold: no flush prompt.
        _ = try await sessions.handle(.send(session: coordinator.session, text: "Plan", model: nil))
        runtimes.emit(coordinator.session, .contextUsage(AgentContextUsage(usedTokens: 120_000, contextWindow: 1_000_000)))
        finish(runtimes, coordinator.session, reply: "Planned")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(runtimes.sent(to: coordinator.session).count, 1)
        XCTAssertTrue(rotated.get().isEmpty)

        // Second turn crosses 200k tokens: Tab automatically submits a MEMORY.md flush turn.
        _ = try await sessions.handle(.send(session: coordinator.session, text: "Continue", model: nil))
        runtimes.emit(coordinator.session, .contextUsage(AgentContextUsage(usedTokens: 215_000, contextWindow: 1_000_000)))
        finish(runtimes, coordinator.session, reply: "Done")
        try await waitUntil { runtimes.sent(to: coordinator.session).count >= 3 }
        let flush = try XCTUnwrap(runtimes.sent(to: coordinator.session).last)
        XCTAssertTrue(flush.contains("MEMORY.md"), flush)
        XCTAssertTrue(flush.contains("215k"), flush)
        XCTAssertTrue(rotated.get().isEmpty, "rotation waits until the flush turn finishes")

        // When the flush turn finishes cleanly, Tab invokes onCoordinatorRollover once.
        finish(runtimes, coordinator.session, reply: "Saved active state to MEMORY.md.")
        try await waitUntil { !rotated.get().isEmpty }
        XCTAssertEqual(rotated.get().count, 1)
        XCTAssertEqual(rotated.get()[0].0, project)
        XCTAssertEqual(rotated.get()[0].1, coordinator.session)
        XCTAssertEqual(rotated.get()[0].2, 215_000)
        XCTAssertTrue(sessions.canCompleteCoordinatorRollover(coordinator.session))

        // If the coordinator is interrupted during flush instead, rollover cancels.
        let second = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        sessions.coordinatorAutoResetThreshold = { p, s in p == project && s == second.session ? 100_000 : nil }
        _ = try await sessions.handle(.send(session: second.session, text: "Work", model: nil))
        runtimes.emit(second.session, .contextUsage(AgentContextUsage(usedTokens: 150_000, contextWindow: 1_000_000)))
        finish(runtimes, second.session, reply: "Working")
        try await waitUntil { runtimes.sent(to: second.session).count >= 2 }
        _ = try await sessions.handle(.interrupt(session: second.session))
        runtimes.emit(second.session, .status(.idle))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(rotated.get().count, 1, "interrupted flush must not rotate the coordinator")
    }
}
