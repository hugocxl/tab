import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

private final class FakeAgentRuntime: AgentSessionRuntime, @unchecked Sendable {
    let callback: @Sendable (AgentRuntimeEvent) -> Void
    let lock = NSLock()
    var onSend: (@Sendable () async throws -> Void)?
    var onSteer: (@Sendable () async throws -> Void)?
    var onApprove: (@Sendable (String, Bool) async throws -> Void)?
    var onInterrupt: (@Sendable () async throws -> Void)?
    var onStop: (@Sendable () -> Void)?
    var onAccess: (@Sendable (AgentAccessMode) async throws -> Void)?
    private var stopCount = 0
    private var submittedModels: [String?] = []
    private var submittedTexts: [String] = []
    var texts: [String] { lock.withLock { submittedTexts } }
    private var submittedEfforts: [AgentReasoningEffort?] = []
    private var currentAccess: AgentAccessMode = .standard
    var providerSession: String? = "provider-resume-id"
    private var prepared: [AgentLaunch] = []
    var launches: [AgentLaunch] { lock.withLock { prepared } }
    var stops: Int { lock.withLock { stopCount } }
    var models: [String?] { lock.withLock { submittedModels } }
    var efforts: [AgentReasoningEffort?] { lock.withLock { submittedEfforts } }
    var access: AgentAccessMode { lock.withLock { currentAccess } }

    init(_ callback: @escaping @Sendable (AgentRuntimeEvent) -> Void) { self.callback = callback }
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        lock.withLock { submittedModels.append(model); submittedEfforts.append(reasoningEffort); submittedTexts.append(text) }
        if let providerSession { callback(.providerSession(providerSession)) }
        if let onSend { try await onSend() }
    }
    func steer(text: String, attachments: [StagedAgentAttachment]) async throws {
        guard let onSteer else { throw AgentRuntimeError("Unsupported") }
        try await onSteer()
    }
    func approve(request: String, allow: Bool) async throws {
        if let onApprove { try await onApprove(request, allow) } else { callback(.status(.idle)) }
    }
    private var allowedTools: Set<String> = []
    var alwaysAllowed: Set<String> { lock.withLock { allowedTools } }
    func approve(request: String, allow: Bool, always: Bool, reason: String?) async throws {
        try await approve(request: request, allow: allow)
    }
    func setAlwaysAllowed(_ tools: Set<String>) async throws { lock.withLock { allowedTools = tools } }
    private var heldGrants: [AgentApprovalGrant]?
    var grants: [AgentApprovalGrant]? { lock.withLock { heldGrants } }
    func setApprovalGrants(_ grants: [AgentApprovalGrant]) async throws {
        lock.withLock { heldGrants = grants; allowedTools = Set(grants.filter { $0.rule == nil }.map(\.tool)) }
    }
    private var chosen: [String] = []
    var decisions: [String] { lock.withLock { chosen } }
    func decide(request: String, decision: String, answers: [String: [String]]?) async throws {
        lock.withLock { chosen.append(request + ":" + decision) }
    }
    func setAccess(_ mode: AgentAccessMode) async throws {
        lock.withLock { currentAccess = mode }
        if let onAccess { try await onAccess(mode) }
    }
    func interrupt() async throws {
        if let onInterrupt { try await onInterrupt() } else { callback(.status(.idle)) }
    }
    func stop() {
        lock.withLock { stopCount += 1 }
        onStop?()
    }
    func prepare(_ launch: AgentLaunch) {
        lock.withLock { prepared.append(launch) }
    }
}

private final class AgentRuntimeBox: @unchecked Sendable {
    let lock = NSLock()
    private var value: FakeAgentRuntime?
    var runtime: FakeAgentRuntime? { lock.withLock { value } }
    func install(_ runtime: FakeAgentRuntime) { lock.withLock { value = runtime } }
}

private final class AgentRuntimeResumes: @unchecked Sendable {
    let lock = NSLock()
    private var recorded: [String?] = []
    var values: [String?] { lock.withLock { recorded } }
    func append(_ value: String?) { lock.withLock { recorded.append(value) } }
}

private final class AgentDirectories: @unchecked Sendable {
    let lock = NSLock()
    private var list: [String] = []
    var values: [String] { lock.withLock { list } }
    func append(_ directory: String) { lock.withLock { list.append(directory) } }
}

private final class AgentEventCount: @unchecked Sendable {
    let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}

private actor AgentSubmissionGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

final class AgentSessionsTests: XCTestCase {
    func testPlanSelectionPersistsAndRejectsMidTurnChanges() async throws {
        let root = try root()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in FakeAgentRuntime(callback) })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        let selected = try await sessions.handle(.setPlan(session: id, enabled: true))
        let decoded = try WireJSON.decode(AgentChatSnapshot.self, from: WireJSON.encode(selected))
        XCTAssertEqual(decoded.planMode, true)
        _ = try await sessions.handle(.setPlan(session: id, enabled: false))
        _ = try await sessions.handle(.send(session: id, text: "Start", model: nil))
        do {
            _ = try await sessions.handle(.setPlan(session: id, enabled: true))
            XCTFail("Must not change a running turn's mode")
        } catch {}
        let active = try await sessions.handle(.read(session: id))
        XCTAssertEqual(active.planMode, false)
    }

    func testActiveFollowupIsPersistedWithoutReplacingTurnOrRestartingRuntime() async throws {
        let root = try root()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSteer = {}
            return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        let first = try await sessions.handle(.send(session: id, text: "Start", model: nil))
        let next = try await sessions.handle(.send(session: id, text: "Focus on tests", model: nil))
        XCTAssertEqual(next.status, .working)
        XCTAssertEqual(next.items.filter { $0.kind == .user }.map(\.text), ["Start", "Focus on tests"])
        XCTAssertEqual(next.turns, first.turns)
        let read = try await sessions.handle(.read(session: id))
        XCTAssertEqual(read, next)
    }

    func testFollowupArrivingAsTheTurnEndsStartsANewTurn() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSteer = {
                callback(.status(.idle))
                throw AgentTurnFinishedError()
            }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        let first = try await sessions.handle(.send(session: id, text: "Start", model: nil))
        XCTAssertEqual(first.status, .working)
        let next = try await sessions.handle(.send(session: id, text: "Late follow-up", model: nil))
        XCTAssertEqual(next.status, .working)
        XCTAssertEqual(next.items.filter { $0.kind == .user }.map(\.text), ["Start", "Late follow-up"])
        XCTAssertEqual(next.turns?.count, 2)
        XCTAssertEqual(box.runtime?.models.count, 2)
    }

    func testContextTelemetryPersistsAndModelChangesClearItWithoutChangingDefaultSelection() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                callback(.resolvedModel("provider-default"))
                callback(.contextUsage(.init(usedTokens: 42_000, contextWindow: 200_000)))
                callback(.status(.idle))
            }
            box.install(runtime)
            return runtime
        })
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        let submitted = try await sessions.handle(.send(session: id, text: "hello", model: nil))
        XCTAssertEqual(submitted.contextUsage, .init(usedTokens: 42_000, contextWindow: 200_000))
        XCTAssertEqual(submitted.resolvedModel, "provider-default")
        XCTAssertNil(submitted.model, "Resolved telemetry must not change provider-default selection semantics")
        sessions.shutdown()

        let restored = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            // Deliberately do not emit new telemetry, to expose stale values.
            runtime.onSend = { callback(.status(.idle)) }
            box.install(runtime)
            return runtime
        })
        defer { restored.shutdown() }
        let recovered = try await restored.handle(.read(session: id))
        XCTAssertEqual(recovered.contextUsage, submitted.contextUsage)
        XCTAssertEqual(recovered.resolvedModel, "provider-default")
        let sameModel = try await restored.handle(.send(session: id, text: "again", model: nil, reasoningEffort: .high))
        XCTAssertEqual(sameModel.contextUsage, submitted.contextUsage, "Effort alone does not invalidate the context capacity")
        let changedModel = try await restored.handle(.send(session: id, text: "switch", model: "other"))
        XCTAssertNil(changedModel.contextUsage)
        XCTAssertNil(changedModel.resolvedModel)
    }

    func testProviderChangeClearsUnestablishedTelemetryAndFencesLateEvents() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { provider, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.providerSession = nil
            runtime.onSend = {
                if provider == .claude {
                    callback(.contextUsage(.init(usedTokens: 123)))
                    callback(.resolvedModel("claude-default"))
                    callback(.failure("startup failed"))
                } else { callback(.status(.idle)) }
            }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        let failed = try await sessions.handle(.send(session: id, text: "hello", model: nil))
        XCTAssertEqual(failed.contextUsage?.usedTokens, 123)
        let old = try XCTUnwrap(box.runtime)
        let switched = try await sessions.handle(.send(session: id, text: "retry", model: nil, provider: .codex))
        XCTAssertNil(switched.contextUsage)
        XCTAssertNil(switched.resolvedModel)
        old.callback(.contextUsage(.init(usedTokens: 999)))
        let latest = try await sessions.handle(.read(session: id))
        XCTAssertNil(latest.contextUsage)
    }

    func testCheckpointsSeparateImmediateFollowupTurnsAndPersist() async throws {
        let storage = try root()
        let repo = try GitTestRepo(commit: false)
        try repo.write("file.txt", "before\n")
        try repo.commit("initial")
        let directory = repo.path
        let sends = AgentEventCount()
        let sessions = try AgentSessions(root: storage, repositoryDirectory: { _ in directory }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                sends.increment()
                let text = sends.count == 1 ? "first\n" : "second\nextra\n"
                try text.write(toFile: directory + "/file.txt", atomically: true, encoding: .utf8)
                callback(.status(.idle))
            }
            return runtime
        })
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.handle(.send(session: id, text: "first", model: nil))
        _ = try await sessions.handle(.send(session: id, text: "follow up immediately", model: nil))
        var snapshot = try await sessions.handle(.read(session: id))
        for _ in 0..<100 where snapshot.turns?.last?.checkpoint == nil {
            try await Task.sleep(for: .milliseconds(30))
            snapshot = try await sessions.handle(.read(session: id))
        }
        let turns = try XCTUnwrap(snapshot.turns)
        XCTAssertEqual(turns.count, 2)
        let first = try XCTUnwrap(turns[0].checkpoint)
        let second = try XCTUnwrap(turns[1].checkpoint)
        XCTAssertEqual(first.files.map(\.path), ["file.txt"])
        XCTAssertEqual(first.additions, 1)
        XCTAssertEqual(first.deletions, 1)
        XCTAssertEqual(second.additions, 2)
        XCTAssertEqual(second.deletions, 1)
        XCTAssertNotEqual(first.id, second.id)
        let historical = try await sessions.checkpoint(.init(session: id, checkpoint: first.id, path: "file.txt"))
        XCTAssertTrue(historical.diff?.rows.contains { $0.text == "+first" } == true)
        XCTAssertFalse(historical.diff?.rows.contains { $0.text == "+second" } == true,
                       "Opening a turn diff must not read the current worktree")
        do {
            _ = try await sessions.checkpoint(.init(session: SessionId(), checkpoint: first.id))
            XCTFail("A checkpoint is scoped to its owning conversation")
        } catch {}
        do {
            _ = try await sessions.checkpoint(.init(session: id, checkpoint: first.id, path: "../outside"))
            XCTFail("Only paths recorded in this checkpoint may be read")
        } catch {}

        for checkpoint in [first, second] {
            let recordURL = storage.appendingPathComponent("checkpoints/" + id.description + "/" + checkpoint.id + ".json")
            let record = try JSONDecoder().decode(AgentCheckpointRecord.self, from: Data(contentsOf: recordURL))
            XCTAssertEqual(record.files, checkpoint.files)
        }
        sessions.shutdown()
        let restored = try AgentSessions(root: storage, repositoryDirectory: { _ in directory })
        defer { restored.shutdown() }
        let saved = try await restored.handle(.read(session: id))
        XCTAssertEqual(saved.turns, turns)
    }

    func testRestartRecoversPersistedBaselineAndCompletedRecordBeforeTranscriptUpdate() async throws {
        for finalRecordExists in [false, true] {
            let storage = try root()
            let repo = try GitTestRepo(commit: false)
            try repo.write("file", "before\n")
            try repo.commit("initial")
            let store = AgentCheckpointStore()
            let before = try store.capture(directory: repo.path)
            try repo.write("file", "after\n")
            let id = SessionId(), userID = UUID().uuidString
            let folder = storage.appendingPathComponent("checkpoints/" + id.description)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(AgentCheckpointPending(turnID: userID, before: before))
                .write(to: folder.appendingPathComponent("pending-" + userID + ".json"))
            if finalRecordExists {
                let after = try store.capture(directory: repo.path)
                let record = AgentCheckpointRecord(before: before, after: after,
                    files: [.init(path: "file", additions: 1, deletions: 1)])
                try JSONEncoder().encode(record).write(to: folder.appendingPathComponent(userID + ".json"))
            }
            let started = Date(timeIntervalSince1970: 100)
            let snapshot = AgentChatSnapshot(session: id, repository: RepositoryId(), provider: .codex,
                turns: [.init(userItemID: userID, startedAt: started,
                    completedAt: finalRecordExists ? started.addingTimeInterval(2) : nil,
                    status: finalRecordExists ? .idle : .working)],
                status: finalRecordExists ? .idle : .working,
                items: [.init(id: userID, kind: .user, text: "Edit the file")])
            let snapshotJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
            let saved = try JSONSerialization.data(withJSONObject: ["snapshot": snapshotJSON, "directory": repo.path])
            try saved.write(to: storage.appendingPathComponent(id.description + ".json"))
            let directory = repo.path
            let sessions = try AgentSessions(root: storage, repositoryDirectory: { _ in directory })
            var recovered = try await sessions.handle(.read(session: id))
            for _ in 0..<100 where recovered.turns?.first?.checkpoint == nil {
                try await Task.sleep(for: .milliseconds(20))
                recovered = try await sessions.handle(.read(session: id))
            }
            let checkpoint = try XCTUnwrap(recovered.turns?.first?.checkpoint)
            XCTAssertEqual(checkpoint.id, userID)
            XCTAssertEqual(checkpoint.additions, 1)
            XCTAssertEqual(checkpoint.deletions, 1)
            let historical = try await sessions.checkpoint(.init(session: id, checkpoint: userID, path: "file"))
            XCTAssertTrue(historical.diff?.rows.contains { $0.text == "-before" } == true)
            sessions.shutdown()
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("pending-" + userID + ".json").path))
        }
    }

    func testStartupRetiresOrphanedCheckpointRecordsAndTheirPrivateRefs() async throws {
        let storage = try root()
        let repo = try GitTestRepo(commit: true)
        let store = AgentCheckpointStore()
        let before = try store.capture(directory: repo.path)
        let after = try store.capture(directory: repo.path)
        let id = SessionId(), oldTurn = UUID().uuidString
        let folder = storage.appendingPathComponent("checkpoints/" + id.description)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(AgentCheckpointRecord(before: before, after: after, files: []))
            .write(to: folder.appendingPathComponent(oldTurn + ".json"))
        try JSONEncoder().encode(AgentCheckpointPending(turnID: oldTurn, before: before))
            .write(to: folder.appendingPathComponent("pending-" + oldTurn + ".json"))
        let snapshot = AgentChatSnapshot(session: id, repository: RepositoryId(), provider: .codex)
        let snapshotJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
        try JSONSerialization.data(withJSONObject: ["snapshot": snapshotJSON, "directory": repo.path])
            .write(to: storage.appendingPathComponent(id.description + ".json"))
        let directory = repo.path
        let sessions = try AgentSessions(root: storage, repositoryDirectory: { _ in directory })
        sessions.shutdown()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertThrowsError(try repo.run("rev-parse", "--verify", before.reference))
        XCTAssertThrowsError(try repo.run("rev-parse", "--verify", after.reference))
        XCTAssertNoThrow(try repo.run("rev-parse", "--verify", "HEAD"))
    }

    func testForkCopiesTheConversationAndForksItsProviderSessionUntilItHasItsOwn() async throws {
        let root = try root(), box = AgentRuntimeBox(), messages = AgentEventCount()
        let factory: AgentSessions.Factory = { _, _, resume, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.providerSession = resume == nil ? "source-conversation" : "forked-conversation"
            runtime.onSend = {
                messages.increment()
                callback(.providerMessage("message-\(messages.count)"))
                callback(.status(.idle))
            }
            box.install(runtime)
            return runtime
        }
        var sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        sessions.launchEnvironment = ["TAB_SERVER_ID": "server"]
        let source = SessionId(), fork = SessionId(), repository = RepositoryId()
        _ = try await sessions.handle(.create(session: source, repository: repository, provider: .claude))
        _ = try await sessions.handle(.setAccess(session: source, mode: .fullAccess))
        _ = try await sessions.handle(.send(session: source, text: "Start", model: "claude-opus-5-5"))
        let original = try await sessions.handle(.read(session: source))
        XCTAssertEqual(original.providerSession, "source-conversation")

        let copied = try await sessions.handle(.fork(session: fork, from: source))
        XCTAssertEqual(copied.session, fork)
        XCTAssertEqual(copied.repository, repository)
        XCTAssertEqual(copied.items.map(\.text), original.items.map(\.text))
        XCTAssertEqual(copied.accessMode, .fullAccess)
        XCTAssertEqual(copied.model, "claude-opus-5-5")
        XCTAssertEqual(copied.status, .idle)
        let again = try await sessions.handle(.fork(session: fork, from: source))
        XCTAssertEqual(again, copied)
        // What the source says after the fork stays out of it, and out of a fork of the fork.
        _ = try await sessions.handle(.send(session: source, text: "More", model: "claude-opus-5-5"))
        let branch = SessionId()
        _ = try await sessions.handle(.fork(session: branch, from: fork))

        // The fork survives a server restart before its first message.
        sessions.shutdown()
        sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        defer { sessions.shutdown() }
        let continued = try await sessions.handle(.send(session: fork, text: "Next", model: "claude-opus-5-5"))
        XCTAssertEqual(box.runtime?.launches.first?.forkSource, "source-conversation")
        XCTAssertEqual(box.runtime?.launches.first?.forkPoint, "message-1")
        XCTAssertEqual(box.runtime?.launches.first?.environment["TAB_AGENT_ID"], fork.description)
        // The fork's system prompt names it, so `tab` commands find its pane.
        XCTAssertTrue(box.runtime?.launches.first?.instructions?.contains("agent pane (agent \(fork))") ?? false)
        XCTAssertEqual(box.runtime?.launches.first?.environment[AgentContext.providedVariable], "1")
        XCTAssertEqual(continued.providerSession, "forked-conversation")
        XCTAssertEqual(continued.items.filter { $0.kind == .user }.map(\.text), ["Start", "Next"])
        let unchanged = try await sessions.handle(.read(session: source))
        XCTAssertEqual(unchanged.items.filter { $0.kind == .user }.map(\.text), ["Start", "More"])

        sessions.shutdown()
        sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        _ = try await sessions.handle(.send(session: fork, text: "Later", model: "claude-opus-5-5"))
        XCTAssertNil(box.runtime?.launches.first?.forkSource, "A fork with its own conversation resumes it")
        XCTAssertNil(box.runtime?.launches.first?.forkPoint)
        _ = try await sessions.handle(.send(session: branch, text: "Branch", model: "claude-opus-5-5"))
        XCTAssertEqual(box.runtime?.launches.first?.forkSource, "source-conversation")
        XCTAssertEqual(box.runtime?.launches.first?.forkPoint, "message-1")
    }

    /// Forking from an earlier message resumes the provider conversation at the message
    /// that turn began after; the runtime turns that into `--resume-session-at`, which
    /// `testClaudeForkForksOnlyUntilItsNewSessionIsKnown` checks against a Claude peer.
    func testForkFromAnEarlierMessageStartsFromBeforeIt() async throws {
        let root = try root(), box = AgentRuntimeBox(), messages = AgentEventCount()
        let factory: AgentSessions.Factory = { _, _, resume, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.providerSession = resume == nil ? "source-conversation" : "forked-conversation"
            runtime.onSend = {
                messages.increment()
                callback(.providerMessage("message-\(messages.count)"))
                callback(.item(AgentChatItem(id: "answer-\(messages.count)", kind: .assistant, text: "Answer \(messages.count)")))
                callback(.status(.idle))
            }
            box.install(runtime)
            return runtime
        }
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        defer { sessions.shutdown() }
        let source = SessionId(), repository = RepositoryId()
        _ = try await sessions.handle(.create(session: source, repository: repository, provider: .claude))
        _ = try await sessions.handle(.send(session: source, text: "First", model: nil))
        _ = try await sessions.handle(.send(session: source, text: "Second", model: nil))
        _ = try await sessions.handle(.send(session: source, text: "Third", model: nil))
        let original = try await sessions.handle(.read(session: source))
        let second = try XCTUnwrap(original.items.first { $0.text == "Second" })
        let fork = SessionId()
        guard case .forked(let copied) = try await sessions.conversation(.fork(session: fork, from: source, repository: nil, at: second.id)) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertEqual(copied.items.map(\.text), ["First", "Answer 1"], "The fork holds what came before that message")
        XCTAssertEqual(copied.status, .idle)
        guard case .forked(let again) = try await sessions.conversation(.fork(session: fork, from: source, repository: nil, at: second.id)) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertEqual(again, copied, "Idempotent")
        _ = try await sessions.handle(.send(session: fork, text: "Second, differently", model: nil))
        XCTAssertEqual(box.runtime?.launches.first?.forkSource, "source-conversation")
        XCTAssertEqual(box.runtime?.launches.first?.forkPoint, "message-1", "It resumes after the first turn's last message")

        let first = try XCTUnwrap(original.items.first { $0.text == "First" })
        let fresh = SessionId()
        guard case .forked(let empty) = try await sessions.conversation(.fork(session: fresh, from: source, repository: nil, at: first.id)) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertNil(empty.providerSession, "Forking at the first message is a new conversation")

        let codex = SessionId()
        _ = try await sessions.handle(.create(session: codex, repository: repository, provider: .codex))
        _ = try await sessions.handle(.send(session: codex, text: "Hi", model: nil))
        let codexSnapshot = try await sessions.handle(.read(session: codex))
        let hi = try XCTUnwrap(codexSnapshot.items.first { $0.kind == .user })
        // Codex forks mid-thread too: at its first message, as a new conversation.
        guard case .forked(let codexFork) = try await sessions.conversation(.fork(session: SessionId(), from: codex, repository: nil, at: hi.id)) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertTrue(codexFork.items.isEmpty)
        XCTAssertNil(codexFork.providerSession)
    }

    func testImportedConversationResumesItsProviderSessionAndIsImportedOnce() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let resumed = AgentRuntimeResumes()
        let factory: AgentSessions.Factory = { _, _, resume, callback in
            resumed.append(resume)
            let runtime = FakeAgentRuntime(callback)
            runtime.providerSession = resume
            runtime.onSend = { callback(.status(.idle)) }
            box.install(runtime)
            return runtime
        }
        var sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        let pane = SessionId(), other = SessionId(), repository = RepositoryId()
        let saved = AgentHistoryTranscript(items: [
            AgentChatItem(id: "u1", kind: .user, text: "Fix the login bug", isComplete: false),
            AgentChatItem(id: "a1", kind: .assistant, text: "Fixed it."),
        ], resolvedModel: "claude-opus-5-5")
        let directories = AgentRuntimeResumes()
        let transcript: @Sendable (String) throws -> AgentHistoryTranscript = { directory in
            directories.append(directory)
            return saved
        }
        let request = AgentHistoryImport(session: pane, repository: repository, provider: .codex, providerSession: "thread-1")

        // An unused pane takes the conversation over, whatever provider it started with.
        _ = try await sessions.handle(.create(session: pane, repository: repository, provider: .claude))
        _ = try await sessions.handle(.setAccess(session: pane, mode: .ask))
        let imported = try await sessions.importHistory(request, transcript: transcript)
        XCTAssertEqual(imported.session, pane)
        XCTAssertEqual(imported.provider, .codex)
        XCTAssertEqual(imported.providerSession, "thread-1")
        XCTAssertEqual(imported.accessMode, .ask)
        XCTAssertEqual(imported.status, .idle)
        XCTAssertEqual(imported.items.prefix(2).map(\.text), ["Fix the login bug", "Fixed it."])
        XCTAssertTrue(imported.items.allSatisfy(\.isComplete))
        XCTAssertEqual(imported.items.last?.kind, .notice)
        XCTAssertEqual(directories.values, [root.path])
        XCTAssertNoThrow(try imported.validate())
        XCTAssertEqual(sessions.openProviderSessions(), ["thread-1"])

        // Importing it again shows the conversation that already continues it.
        let again = try await sessions.importHistory(
            AgentHistoryImport(session: other, repository: repository, provider: .codex, providerSession: "thread-1"),
            transcript: transcript)
        XCTAssertEqual(again.session, pane)
        // A conversation in use can't be replaced.
        do {
            _ = try await sessions.importHistory(
                AgentHistoryImport(session: pane, repository: repository, provider: .claude, providerSession: "other"),
                transcript: transcript)
            XCTFail("An established conversation was replaced")
        } catch {}

        // It survives a restart, and the next message resumes the provider's conversation.
        sessions.shutdown()
        sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        defer { sessions.shutdown() }
        let continued = try await sessions.handle(.send(session: pane, text: "Thanks", model: nil))
        XCTAssertEqual(resumed.values, ["thread-1"])
        XCTAssertNil(box.runtime?.launches.first?.forkSource)
        XCTAssertEqual(continued.providerSession, "thread-1")
        XCTAssertEqual(continued.items.filter { $0.kind == .user }.map(\.text), ["Fix the login bug", "Thanks"])
    }

    func testForkIntoAnotherRepositoryWorksInItsFolder() async throws {
        let root = try root(), box = AgentRuntimeBox(), directories = AgentDirectories()
        let worktree = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let source = SessionId(), fork = SessionId(), repository = RepositoryId(), branch = RepositoryId()
        let factory: AgentSessions.Factory = { _, directory, resume, callback in
            directories.append(directory)
            let runtime = FakeAgentRuntime(callback)
            runtime.providerSession = resume == nil ? "source-conversation" : "forked-conversation"
            runtime.onSend = { callback(.status(.idle)) }
            box.install(runtime)
            return runtime
        }
        let sessions = try AgentSessions(root: root, repositoryDirectory: { $0 == branch ? worktree.path : root.path },
                                         factory: factory)
        defer { sessions.shutdown() }
        _ = try await sessions.handle(.create(session: source, repository: repository, provider: .claude))
        _ = try await sessions.handle(.send(session: source, text: "Plan both fixes", model: nil))

        let copied = try await sessions.handle(.fork(session: fork, from: source, repository: branch))
        XCTAssertEqual(copied.repository, branch)
        XCTAssertEqual(copied.items.filter { $0.kind == .user }.map(\.text), ["Plan both fixes"])
        let again = try await sessions.handle(.fork(session: fork, from: source, repository: branch))
        XCTAssertEqual(again, copied)
        do {
            _ = try await sessions.handle(.fork(session: fork, from: source))
            XCTFail("A fork's ID can't be reused for a fork in another repository")
        } catch {}

        _ = try await sessions.handle(.send(session: fork, text: "Try the first", model: nil))
        XCTAssertEqual(directories.values, [root.path, worktree.path])
        XCTAssertEqual(box.runtime?.launches.first?.forkSource, "source-conversation")
    }

    private func root() throws -> URL {

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testIdempotentCreateSubmissionSnapshotAndResumeAfterRestart() async throws {
        let root = try root()
        let box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            box.install(runtime)
            return runtime
        })
        let id = SessionId(), repository = RepositoryId()
        let create = AgentChatRequest.create(session: id, repository: repository, provider: .claude)
        let initial = try await sessions.handle(create)
        XCTAssertNil(box.runtime, "Create must not launch a provider")
        let duplicate = try await sessions.handle(create)
        XCTAssertEqual(initial, duplicate)
        let submitted = try await sessions.handle(.send(session: id, text: "hello", model: "chosen", reasoningEffort: .high))
        XCTAssertEqual(submitted.status, .working)
        XCTAssertEqual(submitted.providerSession, "provider-resume-id")
        XCTAssertEqual(submitted.items.map(\.text), ["hello"])
        do {
            _ = try await sessions.handle(.send(session: id, text: "duplicate", model: nil))
            XCTFail("Concurrent turns must be refused")
        } catch {}
        sessions.shutdown()
        let resumed = AgentRuntimeBox()
        let restored = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, resume, callback in
            XCTAssertEqual(resume, "provider-resume-id")
            let runtime = FakeAgentRuntime(callback)
            resumed.install(runtime)
            return runtime
        })
        defer { restored.shutdown() }
        let recovered = try await restored.handle(.read(session: id))
        XCTAssertEqual(recovered.status, .failed)
        XCTAssertEqual(recovered.reasoningEffort, .high)
        XCTAssertEqual(recovered.model, "chosen")
        XCTAssertTrue(recovered.items.contains { $0.kind == .notice && $0.text.contains("interrupted") })
        XCTAssertNil(resumed.runtime, "Recovery is read-only until the next send")
        let reset = try await restored.handle(.send(session: id, text: "resume", model: nil))
        XCTAssertNil(reset.model)
        XCTAssertNil(reset.reasoningEffort)
        XCTAssertNotNil(resumed.runtime)
    }

    func testSynchronousCompletionIsNotOverwrittenBySendAndLateCallbacksCannotReopenClosedSession() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = { callback(.status(.idle)) }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        let submitted = try await sessions.handle(.send(session: id, text: "hello", model: nil))
        XCTAssertEqual(submitted.status, .idle)
        XCTAssertTrue(sessions.hasSessions, "An idle provider process must still keep the server busy")
        let closed = try await sessions.handle(.close(session: id))
        box.runtime?.callback(.status(.working))
        box.runtime?.callback(.textDelta(id: "late", text: "must be ignored"))
        let read = try await sessions.handle(.read(session: id))
        XCTAssertEqual(read, closed)
        XCTAssertFalse(sessions.hasSessions)
    }

    func testOutputIsBoundedAndBurstEventsAreCoalesced() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let notified = expectation(description: "coalesced revision")
        notified.assertForOverFulfill = false
        let events = AgentEventCount()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, changed: { _, _ in
            events.increment()
            notified.fulfill()
        }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                for _ in 0..<100 { callback(.textDelta(id: "answer", text: String(repeating: "🙂", count: 1000))) }
            }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        let snapshot = try await sessions.handle(.send(session: id, text: "hello", model: nil))
        try snapshot.validate()
        XCTAssertLessThanOrEqual(snapshot.items.last?.text.utf8.count ?? 0, 64 * 1024)
        XCTAssertTrue(snapshot.items.last?.text.hasPrefix("[Earlier text truncated]") == true)
        XCTAssertFalse(snapshot.items.last?.text.contains("�") == true)
        XCTAssertGreaterThan(snapshot.revision, 100)
        await fulfillment(of: [notified], timeout: 2)
        XCTAssertLessThan(events.count, 20, "A burst must not emit an event per token")
    }

    func testCrashRecoveryMarksActiveCheckpointInterruptedWithoutLaunching() async throws {
        struct Checkpoint: Encodable {
            var snapshot: AgentChatSnapshot
            var directory: String
        }
        let root = try root(), session = SessionId()
        let user = AgentChatItem(kind: .user, text: "request before crash")
        let snapshot = AgentChatSnapshot(session: session, repository: RepositoryId(), provider: .claude,
                                         providerSession: "resume",
                                         turns: [.init(userItemID: user.id, startedAt: Date(timeIntervalSinceNow: -10))],
                                         status: .working, revision: 9,
                                         items: [user, AgentChatItem(kind: .assistant, text: "partial", isComplete: false)])
        try JSONEncoder().encode(Checkpoint(snapshot: snapshot, directory: root.path))
            .write(to: root.appendingPathComponent(session.description + ".json"))
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            XCTFail("Recovery must never launch a provider")
            return FakeAgentRuntime(callback)
        })
        defer { sessions.shutdown() }
        let read = try await sessions.handle(.read(session: session))
        XCTAssertEqual(read.status, .failed)
        XCTAssertEqual(read.providerSession, "resume")
        XCTAssertGreaterThan(read.revision, snapshot.revision)
        XCTAssertTrue(read.items.allSatisfy(\.isComplete))
        XCTAssertEqual(read.turns?.last?.status, .failed)
        XCTAssertEqual(read.turns?.last?.outcome, .interrupted)
        XCTAssertNotNil(read.turns?.last?.completedAt)
    }

    func testCloseWinsAgainstInFlightSubmissionAndRepositoryRemovalClosesAgents() async throws {
        let root = try root()
        let started = expectation(description: "submission started")
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                started.fulfill()
                try await Task.sleep(nanoseconds: 150_000_000)
                callback(.status(.working))
            }
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId(), repository = RepositoryId()
        _ = try await sessions.handle(.create(session: session, repository: repository, provider: .codex))
        let sending = Task { try await sessions.handle(.send(session: session, text: "hello", model: nil)) }
        await fulfillment(of: [started], timeout: 2)
        sessions.close(repository: repository)
        let closed = try await sessions.handle(.read(session: session))
        XCTAssertEqual(closed.status, .closed)
        let submitted = try await sending.value
        XCTAssertEqual(submitted.status, .closed)
        XCTAssertEqual(submitted, closed)
    }

    func testPendingApprovalsSurviveTrimmingAndEscapedSnapshotFitsFrame() async throws {
        let root = try root()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                callback(.item(AgentChatItem(id: "permission", kind: .approval,
                                            text: String(repeating: "Command ", count: 1000),
                                            detail: String(repeating: "🙂\0", count: 10000), isComplete: false)))
                for index in 0..<520 {
                    callback(.item(AgentChatItem(id: "tool-\(index)", kind: .tool,
                                                text: String(repeating: "\0", count: 2000))))
                }
                callback(.status(.waiting))
            }
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        let waiting = try await sessions.handle(.send(session: session, text: "hello", model: nil))
        XCTAssertTrue(waiting.items.contains { $0.id == "permission" && !$0.isComplete })
        let permission = try XCTUnwrap(waiting.items.first { $0.id == "permission" })
        XCTAssertTrue(permission.text.hasPrefix("[Earlier text truncated]"))
        XCTAssertTrue(permission.detail?.hasPrefix("[Earlier text truncated]") == true)
        XCTAssertFalse(permission.detail?.contains("�") == true)
        try waiting.validate()
        let frame = try FrameEncoder.encode(Message.reply(RequestId(1), .agentChat(waiting)))
        XCTAssertLessThan(frame.count, Limits.maxFrame)
        let approved = try await sessions.handle(.approve(session: session, request: "permission", allow: true))
        XCTAssertEqual(approved.status, .idle)
    }

    func testServerSubmissionDeadlineStopsGenerationBeforeClientBudget() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, submissionTimeout: 0.02,
                                         factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                try await Task.sleep(nanoseconds: 100_000_000)
                callback(.status(.working))
            }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        let failed = try await sessions.handle(.send(session: session, text: "hello", model: nil))
        XCTAssertEqual(failed.status, .failed)
        XCTAssertTrue(failed.items.contains { $0.text.contains("timed out") })
        try await Task.sleep(nanoseconds: 150_000_000)
        let read = try await sessions.handle(.read(session: session))
        XCTAssertEqual(read, failed, "Late callbacks must not revive a timed-out runtime")
        XCTAssertEqual(box.runtime?.stops, 1)
    }

    func testFailureRetryUsesNewRuntimeAndIgnoresOldGeneration() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "first", model: "invalid-model"))
        let old = try XCTUnwrap(box.runtime)
        old.callback(.failure("disconnected"))
        let failed = try await sessions.handle(.read(session: session))
        XCTAssertEqual(failed.status, .failed)
        let retried = try await sessions.handle(.send(session: session, text: "retry", model: nil))
        XCTAssertFalse(old === box.runtime)
        XCTAssertEqual(retried.status, .working)
        XCTAssertNil(retried.model, "nil explicitly resets a failed model choice to the provider default")
        let replacement = try XCTUnwrap(box.runtime)
        XCTAssertEqual(replacement.models.count, 1)
        XCTAssertEqual(replacement.models, [nil])
        old.callback(.status(.idle))
        old.callback(.providerSession("stale"))
        let read = try await sessions.handle(.read(session: session))
        XCTAssertEqual(read, retried)
    }

    func testApprovingOneOfSeveralPermissionsKeepsRemainingApprovalWaiting() async throws {
        let root = try root()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                for id in ["first", "second"] {
                    callback(.item(AgentChatItem(id: id, kind: .approval, text: "Allow?", isComplete: false)))
                }
                callback(.status(.waiting))
            }
            runtime.onApprove = { id, _ in
                callback(.item(AgentChatItem(id: id, kind: .approval, text: "Approved")))
                callback(.status(id == "first" ? .waiting : .idle))
            }
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.handle(.send(session: session, text: "hello", model: nil))
        let waiting = try await sessions.handle(.approve(session: session, request: "first", allow: true))
        XCTAssertEqual(waiting.status, .waiting)
        XCTAssertTrue(waiting.items.contains { $0.id == "second" && !$0.isComplete })
        let approved = try await sessions.handle(.approve(session: session, request: "second", allow: false))
        XCTAssertEqual(approved.status, .idle)
    }

    func testInterruptAcknowledgmentWaitsForAuthoritativeCompletionAndKeepsRuntimeReusable() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onInterrupt = {} // Acknowledged, but the provider has not finished the turn.
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.handle(.send(session: session, text: "hello", model: nil))
        let runtime = try XCTUnwrap(box.runtime)
        let acknowledged = try await sessions.handle(.interrupt(session: session))
        XCTAssertEqual(acknowledged.status, .working)
        XCTAssertEqual(runtime.stops, 0)
        runtime.callback(.status(.idle))
        let completed = try await sessions.handle(.read(session: session))
        XCTAssertEqual(completed.status, .idle)
        XCTAssertTrue(completed.items.contains { $0.kind == .notice && $0.text == "Agent interrupted." })
        XCTAssertEqual(completed.turns?.last?.outcome, .interrupted, "The reusable idle state must retain an observed user stop")
        XCTAssertEqual(runtime.stops, 0)
        let next = try await sessions.handle(.send(session: session, text: "next turn", model: nil))
        XCTAssertEqual(next.status, .working)
        XCTAssertTrue(runtime === box.runtime)
    }

    func testUnresponsiveInterruptIsStoppedOnlyAfterBoundedCompletionTimeout() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, interruptTimeout: 0.02,
                                         factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onInterrupt = {}
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "hello", model: nil))
        let acknowledged = try await sessions.handle(.interrupt(session: session))
        XCTAssertEqual(acknowledged.status, .working)
        XCTAssertEqual(box.runtime?.stops, 0)
        try await Task.sleep(nanoseconds: 100_000_000)
        let stopped = try await sessions.handle(.read(session: session))
        XCTAssertEqual(stopped.status, .idle, "A stop the provider ignores still ends as a stop, not a failure")
        XCTAssertEqual(stopped.turns?.last?.outcome, .interrupted)
        XCTAssertTrue(stopped.items.contains { $0.kind == .notice && $0.text == "Agent interrupted." })
        XCTAssertEqual(box.runtime?.stops, 1)
        let resumed = try await sessions.handle(.send(session: session, text: "carry on", model: nil))
        XCTAssertEqual(resumed.status, .working)
    }

    /// A stopped or failed turn used to leave its unfinished tools `running` forever.
    func testToolsStillRunningWhenATurnEndsEarlyBecomeInterrupted() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, interruptTimeout: 0.02,
                                         factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onInterrupt = {}
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "build", model: nil))
        let running = AgentChatItem(id: "bash", kind: .tool, text: "Bash", isComplete: false,
                                    tool: AgentToolActivity(name: "Bash", category: .command, status: .running))
        let finished = AgentChatItem(id: "read", kind: .tool, text: "Read", isComplete: true,
                                     tool: AgentToolActivity(name: "Read", category: .read, status: .completed))
        box.runtime?.callback(.item(running))
        box.runtime?.callback(.item(finished))
        _ = try await sessions.handle(.interrupt(session: session))
        try await Task.sleep(nanoseconds: 100_000_000)
        let stopped = try await sessions.handle(.read(session: session))
        XCTAssertEqual(stopped.items.first { $0.id == "bash" }?.tool?.status, .interrupted)
        XCTAssertEqual(stopped.items.first { $0.id == "read" }?.tool?.status, .completed)
        XCTAssertTrue(stopped.items.allSatisfy(\.isComplete))

        _ = try await sessions.handle(.send(session: session, text: "again", model: nil))
        box.runtime?.callback(.item(AgentChatItem(id: "bash-2", kind: .tool, text: "Bash", isComplete: false,
                                                  tool: AgentToolActivity(name: "Bash", category: .command, status: .running))))
        box.runtime?.callback(.failure("Provider crashed"))
        try await Task.sleep(nanoseconds: 50_000_000)
        let failed = try await sessions.handle(.read(session: session))
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.items.first { $0.id == "bash-2" }?.tool?.status, .interrupted)
    }

    /// A stop the provider refused used to leave the turn working forever.
    func testAFailedInterruptEndsTheTurnByStoppingTheProvider() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onInterrupt = { throw AgentRuntimeError("broken pipe") }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "hello", model: nil))
        let stopped = try await sessions.handle(.interrupt(session: session))
        XCTAssertEqual(stopped.status, .idle)
        XCTAssertEqual(stopped.turns?.last?.outcome, .interrupted)
        XCTAssertTrue(stopped.items.contains { $0.text.contains("didn't take the stop") })
        // The provider process is stopped off the sessions queue, after the reply.
        for _ in 0..<500 where box.runtime?.stops != 1 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(box.runtime?.stops, 1)
        XCTAssertEqual(stopped.queuePaused, true, "Stop still holds the queue")
    }

    func testInterruptDuringStartupSettlesSendImmediatelyAndFencesLateCallbacks() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let gate = AgentSubmissionGate()
        let started = expectation(description: "startup blocked")
        let settled = expectation(description: "pending send settled without waiting for runtime")
        let stopped = expectation(description: "startup runtime stopped")
        let lateCallbacks = expectation(description: "old runtime callbacks delivered")
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let first = box.runtime == nil
            let runtime = FakeAgentRuntime(callback)
            if first {
                runtime.onSend = {
                    started.fulfill()
                    await gate.wait() // Deliberately ignores task cancellation.
                    callback(.providerSession("stale-startup-session"))
                    callback(.status(.working))
                    callback(.item(AgentChatItem(id: "stale", kind: .assistant, text: "must be ignored")))
                    lateCallbacks.fulfill()
                }
                runtime.onInterrupt = { XCTFail("A startup without a turn must be stopped, not gracefully interrupted") }
                runtime.onStop = { stopped.fulfill() }
            }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .codex))
        let sending = Task {
            let snapshot = try await sessions.handle(.send(session: session, text: "hello", model: nil))
            settled.fulfill()
            return snapshot
        }
        await fulfillment(of: [started], timeout: 2)
        let interrupted = try await sessions.handle(.interrupt(session: session))
        XCTAssertEqual(interrupted.status, .idle)
        XCTAssertTrue(interrupted.items.contains { $0.kind == .notice && $0.text == "Agent interrupted." })
        await fulfillment(of: [settled, stopped], timeout: 1)
        let submission = try await sending.value
        XCTAssertEqual(submission, interrupted)
        let restarted = try await sessions.handle(.send(session: session, text: "retry", model: nil))
        XCTAssertEqual(restarted.status, .working)
        await gate.release()
        await fulfillment(of: [lateCallbacks], timeout: 2)
        let read = try await sessions.handle(.read(session: session))
        XCTAssertEqual(read, restarted, "Neither cancelled completion nor provider callbacks may mutate the replacement generation")
    }

    func testAcceptedCreateWinsAgainstConcurrentIdleShutdownReservation() async throws {
        for stopIfIdle in [true, false] {
            let fixture = try CoreTestServer(start: false)
            let server = fixture.server
            defer {
                server.agents.shutdown()
                withExtendedLifetime(fixture) {}
            }
            let directoryEntered = expectation(description: "create entered directory check")
            let shutdownAttempted = expectation(description: "idle stop attempted")
            let gate = DispatchSemaphore(value: 0)
            server.agents.checkDirectory = { _ in
                directoryEntered.fulfill()
                gate.wait()
            }
            let session = SessionId()
            let creating = Task {
                try await server.agents.handle(.create(session: session, repository: server.homeRepository, provider: .codex))
            }
            await fulfillment(of: [directoryEntered], timeout: 2)
            let stopping = Task.detached {
                shutdownAttempted.fulfill()
                return stopIfIdle ? server.requestStopIfIdle() : server.requestStop(force: false)
            }
            await fulfillment(of: [shutdownAttempted], timeout: 2)
            gate.signal()
            let created = try await creating.value
            let stopped = await stopping.value
            XCTAssertEqual(stopped, .serverBusy)
            XCTAssertFalse(server.stopping)
            let read = try await server.agents.handle(.read(session: session))
            XCTAssertEqual(read, created)
        }
    }

    func testIdleShutdownWinningReservationRejectsConcurrentCreate() async throws {
        let fixture = try CoreTestServer(start: false)
        let server = fixture.server
        defer {
            server.agents.shutdown()
            withExtendedLifetime(fixture) {}
        }
        XCTAssertEqual(server.requestStopIfIdle(), .serverStopping)
        do {
            _ = try await server.agents.handle(.create(session: SessionId(), repository: server.homeRepository, provider: .claude))
            XCTFail("No create may succeed after idle shutdown reserves the store")
        } catch {}
    }

    func testBusyTerminalsDoNotLeaveAgentsRefusedAfterIdleStopRequest() throws {
        let fixture = try CoreTestServer()
        let client = try fixture.connect()
        let repository = try client.home()
        _ = try client.createSession(repository: repository, directory: fixture.root.path)
        XCTAssertEqual(fixture.server.requestStopIfIdle(), .serverBusy)
        XCTAssertEqual(fixture.server.requestStop(force: false), .serverBusy)
        let result = try client.request(.agentChat(.create(session: SessionId(), repository: repository, provider: .codex)))
        guard case .agentChat(let snapshot) = result else { return XCTFail("Busy terminals must not freeze the agent store") }
        XCTAssertEqual(snapshot.status, .idle)
    }

    func testFailedFirstAttemptCanSwitchProviderAndOriginalCreateSeedReconnectsToSelectedProvider() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { provider, _, resume, callback in
            XCTAssertNil(resume)
            let runtime = FakeAgentRuntime(callback)
            if provider == .claude {
                runtime.providerSession = nil
                runtime.onSend = { throw AgentRuntimeError("CLI unavailable") }
            }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId(), repository = RepositoryId()
        let seed = AgentChatRequest.create(session: session, repository: repository, provider: .claude)
        _ = try await sessions.handle(seed)
        let failed = try await sessions.handle(.send(session: session, text: "first attempt", model: nil))
        XCTAssertEqual(failed.status, .failed)
        XCTAssertNil(failed.providerSession)
        XCTAssertTrue(failed.items.contains { $0.kind == .user })
        let selected = try await sessions.handle(.send(session: session, text: "retry with Codex", model: "gpt-6.1-sol",
                                                       reasoningEffort: .xhigh, provider: .codex))
        XCTAssertEqual(selected.provider, .codex)
        XCTAssertEqual(selected.status, .working)
        XCTAssertEqual(selected.model, "gpt-6.1-sol")
        XCTAssertEqual(selected.reasoningEffort, .xhigh)
        XCTAssertEqual(box.runtime?.efforts, [.xhigh])
        let reconnected = try await sessions.handle(seed)
        XCTAssertEqual(reconnected, selected, "The persisted pane's seed cannot overwrite the authoritative provider")
        do {
            _ = try await sessions.handle(.send(session: session, text: "busy switch", model: nil, provider: .claude))
            XCTFail("A busy provider cannot switch")
        } catch {}
        let unchanged = try await sessions.handle(.read(session: session))
        XCTAssertEqual(unchanged, selected)
    }

    func testEstablishedConversationSwitchesProviderWithItsTranscript() async throws {
        let root = try root(), box = AgentRuntimeBox(), resumes = AgentRuntimeResumes()
        let codexSessionAfterFailure = AgentEventCount()
        let factory: AgentSessions.Factory = { provider, _, resume, callback in
            resumes.append(resume)
            let runtime = FakeAgentRuntime(callback)
            if provider == .claude {
                runtime.providerSession = "claude-1"
                runtime.onSend = {
                    callback(.textDelta(id: "reply", text: "hi there"))
                    callback(.status(.idle))
                }
            } else {
                // Codex fails before naming its conversation once, so the handoff must survive a restart.
                runtime.providerSession = codexSessionAfterFailure.count == 0 ? nil : "codex-1"
                runtime.onSend = {
                    if codexSessionAfterFailure.count == 0 {
                        codexSessionAfterFailure.increment()
                        callback(.failure("boom"))
                    } else { callback(.status(.idle)) }
                }
            }
            box.install(runtime)
            return runtime
        }
        let session = SessionId(), repository = RepositoryId()
        var sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        _ = try await sessions.handle(.create(session: session, repository: repository, provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "hello", model: nil))
        let established = try await sessions.handle(.read(session: session))
        XCTAssertEqual(established.providerSession, "claude-1")
        XCTAssertEqual(established.turns?.first?.rewindable, true)

        let switched = try await sessions.handle(.send(session: session, text: "carry on", model: nil, provider: .codex))
        XCTAssertEqual(switched.provider, .codex)
        XCTAssertNil(switched.providerSession)
        XCTAssertEqual(switched.turns?.first?.rewindable, false, "The old provider's fork points can't resume under the new one")
        XCTAssertEqual(resumes.values.last, .some(nil), "The new provider starts its own conversation")
        let handedOff = try XCTUnwrap(box.runtime?.texts.last)
        XCTAssertTrue(handedOff.contains("[User]\nhello"))
        XCTAssertTrue(handedOff.contains("[Assistant]\nhi there"))
        XCTAssertTrue(handedOff.contains("Claude"))
        XCTAssertTrue(handedOff.hasSuffix("\n\ncarry on"))
        XCTAssertFalse(handedOff.contains("Switched to"), "Notices stay out of the transcript")
        let shown = try await sessions.handle(.read(session: session))
        XCTAssertEqual(shown.items.last { $0.kind == .user }?.text, "carry on", "The transcript shows only what the user typed")

        sessions.shutdown()
        sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        defer { sessions.shutdown() }
        _ = try await sessions.handle(.send(session: session, text: "retry", model: nil, provider: .codex))
        let retried = try XCTUnwrap(box.runtime?.texts.last)
        XCTAssertTrue(retried.contains("[User]\nhello"), "Until the new provider names its conversation, each message carries the transcript")
        XCTAssertTrue(retried.contains("[User]\ncarry on"))
        XCTAssertTrue(retried.hasSuffix("\n\nretry"))
        let resumed = try await sessions.handle(.read(session: session))
        XCTAssertEqual(resumed.providerSession, "codex-1")
        _ = try await sessions.handle(.send(session: session, text: "next", model: nil, provider: .codex))
        XCTAssertEqual(box.runtime?.texts.last, "next")
    }

    func testUnsupportedEffortAndBusyConfigurationChangesLeaveSnapshotUntouched() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        let original = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        do {
            _ = try await sessions.handle(.send(session: session, text: "unsupported", model: "claude-haiku-4-5",
                                               reasoningEffort: .init(rawValue: "bad\nvalue")))
            XCTFail("Control characters are not valid effort values")
        } catch {}
        do {
            _ = try await sessions.handle(.send(session: session, text: "invalid effort", model: "claude-opus-5-5",
                                               reasoningEffort: .init(rawValue: ""), provider: .claude))
            XCTFail("Validate effort before changing providers")
        } catch {}
        XCTAssertNil(box.runtime)
        let untouched = try await sessions.handle(.read(session: session))
        XCTAssertEqual(untouched, original)
        let working = try await sessions.handle(.send(session: session, text: "valid", model: "claude-opus-5-5",
                                                      reasoningEffort: .low))
        do {
            _ = try await sessions.handle(.send(session: session, text: "change while busy", model: nil,
                                               reasoningEffort: .medium))
            XCTFail("Cannot change an active turn's selection")
        } catch {}
        let afterBusy = try await sessions.handle(.read(session: session))
        XCTAssertEqual(afterBusy, working)
    }

    /// A running Claude changes model and effort in place, so the conversation keeps its
    /// runtime, its process and its background agents; the runtime gets each selection.
    func testClaudeSelectionChangeKeepsTheRunningRuntime() async throws {
        let root = try root(), box = AgentRuntimeBox(), created = AgentRuntimeResumes()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { provider, _, resume, callback in
            XCTAssertEqual(provider, .claude)
            created.append(resume)
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = { callback(.status(.idle)) }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "one", model: "claude-opus-5-5", reasoningEffort: .low))
        let old = try XCTUnwrap(box.runtime)
        let selected = try await sessions.handle(.send(session: session, text: "two", model: "claude-opus-5-5", reasoningEffort: .max))
        XCTAssertEqual(selected.providerSession, "provider-resume-id")
        XCTAssertEqual(selected.reasoningEffort, .max)
        XCTAssertTrue(old === box.runtime, "no restart for a new effort")
        let reset = try await sessions.handle(.send(session: session, text: "default", model: nil, reasoningEffort: nil))
        XCTAssertNil(reset.model)
        XCTAssertNil(reset.reasoningEffort)
        XCTAssertEqual(reset.providerSession, "provider-resume-id")
        XCTAssertTrue(old === box.runtime, "nor for a new model")
        XCTAssertEqual(created.values.count, 1)
        XCTAssertEqual(box.runtime?.models, ["claude-opus-5-5", "claude-opus-5-5", nil])
        XCTAssertEqual(box.runtime?.efforts, [.low, .max, nil])
        XCTAssertFalse(reset.items.contains { $0.text.contains("restarts Claude") })
    }

    func testSuccessfulTurnWithoutProviderIDHandsOffItsHistoryAfterRestart() async throws {
        let root = try root(), box = AgentRuntimeBox(), resumes = AgentRuntimeResumes()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.providerSession = nil
            runtime.onSend = { callback(.status(.idle)) }
            return runtime
        })
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "completed without output", model: nil))
        sessions.shutdown()
        let recovered = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, resume, callback in
            resumes.append(resume)
            let runtime = FakeAgentRuntime(callback)
            box.install(runtime)
            return runtime
        })
        defer { recovered.shutdown() }
        let before = try await recovered.handle(.read(session: session))
        XCTAssertNil(before.providerSession)
        let switched = try await recovered.handle(.send(session: session, text: "switch", model: nil, provider: .codex))
        XCTAssertEqual(switched.provider, .codex)
        XCTAssertEqual(resumes.values, [nil])
        let delivered = try XCTUnwrap(box.runtime?.texts.last)
        XCTAssertTrue(delivered.contains("[User]\ncompleted without output"), "Successful-turn history must survive bounded transcript persistence")
        XCTAssertTrue(delivered.hasSuffix("\n\nswitch"))
    }

    func testAccessChangesApplyToPendingApprovalsPersistAndConfigureReplacementRuntime() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                callback(.item(AgentChatItem(id: "search", kind: .approval, text: "WebSearch", isComplete: false)))
                callback(.item(AgentChatItem(id: "command", kind: .approval, text: "Bash", isComplete: false)))
                callback(.status(.waiting))
            }
            runtime.onAccess = { mode in
                if mode == .standard {
                    callback(.item(AgentChatItem(id: "search", kind: .approval, text: "Automatically approved")))
                    callback(.status(.waiting))
                } else if mode == .fullAccess {
                    callback(.item(AgentChatItem(id: "search", kind: .approval, text: "Automatically approved")))
                    callback(.item(AgentChatItem(id: "command", kind: .approval, text: "Automatically approved")))
                    callback(.status(.working))
                }
            }
            box.install(runtime)
            return runtime
        })
        let session = SessionId(), repository = RepositoryId()
        let initial = try await sessions.handle(.create(session: session, repository: repository, provider: .claude))
        XCTAssertEqual(initial.accessMode, .standard, "Nobody chose access, so it asks before edits and commands")
        let ask = try await sessions.handle(.setAccess(session: session, mode: .ask))
        XCTAssertEqual(ask.accessMode, .ask)
        XCTAssertNil(box.runtime, "Changing access before the first send must not launch a provider")
        let waiting = try await sessions.handle(.send(session: session, text: "search then run", model: nil))
        XCTAssertEqual(waiting.status, .waiting)
        XCTAssertEqual(box.runtime?.access, .ask)
        let runtime = try XCTUnwrap(box.runtime)
        let standard = try await sessions.handle(.setAccess(session: session, mode: .standard))
        XCTAssertEqual(standard.accessMode, .standard)
        XCTAssertEqual(standard.status, .waiting)
        XCTAssertTrue(standard.items.contains { $0.id == "search" && $0.isComplete })
        XCTAssertTrue(standard.items.contains { $0.id == "command" && !$0.isComplete })
        XCTAssertTrue(runtime === box.runtime)
        let full = try await sessions.handle(.setAccess(session: session, mode: .fullAccess))
        XCTAssertEqual(full.status, .working)
        XCTAssertEqual(full.accessMode, .fullAccess)
        XCTAssertTrue(full.items.filter { $0.kind == .approval }.allSatisfy(\.isComplete))
        XCTAssertEqual(runtime.stops, 0, "Changing pending approvals must not restart the active turn")
        let refreshed = try await sessions.handle(.create(session: session, repository: repository, provider: .claude))
        XCTAssertEqual(refreshed, full)
        sessions.shutdown()

        let replacement = AgentRuntimeBox()
        let restored = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, resume, callback in
            XCTAssertEqual(resume, "provider-resume-id")
            let runtime = FakeAgentRuntime(callback)
            replacement.install(runtime)
            return runtime
        })
        defer { restored.shutdown() }
        let persisted = try await restored.handle(.read(session: session))
        XCTAssertEqual(persisted.accessMode, .fullAccess)
        _ = try await restored.handle(.send(session: session, text: "continue", model: nil))
        XCTAssertEqual(replacement.runtime?.access, .fullAccess, "Persisted explicit access must be installed before send")
    }

    func testAccessCompletionCannotMutateClosedGeneration() async throws {
        let root = try root()
        let gate = AgentSubmissionGate()
        let entered = expectation(description: "access update in flight")
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onAccess = { mode in
                guard mode == .fullAccess else { return }
                entered.fulfill()
                await gate.wait()
                callback(.item(AgentChatItem(id: "late", kind: .approval, text: "Automatically approved")))
                callback(.status(.working))
            }
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.setAccess(session: session, mode: .standard))
        _ = try await sessions.handle(.send(session: session, text: "start", model: nil))
        let changing = Task { try await sessions.handle(.setAccess(session: session, mode: .fullAccess)) }
        await fulfillment(of: [entered], timeout: 2)
        let closed = try await sessions.handle(.close(session: session))
        await gate.release()
        let returned = try await changing.value
        XCTAssertEqual(returned, closed)
        let read = try await sessions.handle(.read(session: session))
        XCTAssertEqual(read, closed)
        XCTAssertFalse(read.items.contains { $0.id == "late" })
    }

    func testTurnsRecordRealAcceptanceCompletionAndDoNotRewriteCompletedHistory() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        let before = Date()
        let sent = try await sessions.handle(.send(session: session, text: "first turn", model: nil))
        let turn = try XCTUnwrap(sent.turns?.first)
        XCTAssertEqual(turn.userItemID, sent.items.first { $0.kind == .user }?.id)
        XCTAssertGreaterThanOrEqual(turn.startedAt, before)
        XCTAssertLessThanOrEqual(turn.startedAt, Date())
        XCTAssertEqual(turn.status, .working)
        XCTAssertNil(turn.completedAt)
        box.runtime?.callback(.status(.waiting))
        let waiting = try await sessions.handle(.read(session: session))
        XCTAssertEqual(waiting.turns?.first?.status, .waiting)
        XCTAssertEqual(waiting.turns?.first?.startedAt, turn.startedAt)
        box.runtime?.callback(.status(.idle))
        let completed = try await sessions.handle(.read(session: session))
        let finished = try XCTUnwrap(completed.turns?.first)
        let end = try XCTUnwrap(finished.completedAt)
        XCTAssertGreaterThanOrEqual(end, finished.startedAt)
        XCTAssertEqual(finished.status, .idle)
        XCTAssertEqual(finished.outcome, .completed)
        XCTAssertNotNil(completed.items.first { $0.kind == .user }?.createdAt)
        let second = try await sessions.handle(.send(session: session, text: "second turn", model: nil))
        XCTAssertEqual(second.turns?.count, 2)
        XCTAssertEqual(second.turns?.first, finished)
        let closed = try await sessions.handle(.close(session: session))
        XCTAssertEqual(closed.turns?.first, finished, "Closing a later turn must not replace a previous completion time/status")
        XCTAssertEqual(closed.turns?.last?.status, .closed)
        XCTAssertEqual(closed.turns?.last?.outcome, .cancelled)
        XCTAssertNotNil(closed.turns?.last?.completedAt)
        let read = try await sessions.handle(.read(session: session))
        XCTAssertEqual(read.turns, closed.turns)
        let decoded = try WireJSON.decode(AgentChatSnapshot.self, from: WireJSON.encode(closed))
        XCTAssertEqual(decoded.turns, closed.turns)
        try decoded.validate()
    }

    func testObservedItemDatesAndRunIdentitySurviveProviderReplacements() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .codex))
        let sent = try await sessions.handle(.send(session: session, text: "First", model: nil))
        let runtime = try XCTUnwrap(box.runtime)
        runtime.callback(.item(.init(id: "answer", kind: .assistant, text: "A", isComplete: false)))
        let initial = try await sessions.handle(.read(session: session))
        let first = try XCTUnwrap(initial.items.first { $0.id == "answer" })
        XCTAssertNotNil(first.createdAt)
        XCTAssertEqual(first.workContext?.runID, "native-turn:" + (sent.turns?.last?.userItemID ?? ""))
        runtime.callback(.textDelta(id: "answer", text: "B"))
        runtime.callback(.item(.init(id: "answer", kind: .assistant, text: "AB")))
        let replaced = try await sessions.handle(.read(session: session))
        let final = try XCTUnwrap(replaced.items.first { $0.id == "answer" })
        XCTAssertEqual(final.createdAt, first.createdAt)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(final.updatedAt), try XCTUnwrap(first.updatedAt))
        XCTAssertEqual(final.workContext?.runID, first.workContext?.runID)
        runtime.callback(.status(.idle))
        let next = try await sessions.handle(.send(session: session, text: "Next", model: nil))
        let secondUser = try XCTUnwrap(next.items.last { $0.kind == .user })
        XCTAssertEqual(secondUser.workContext?.runID, "native-turn:" + secondUser.id)
        XCTAssertNotEqual(secondUser.workContext?.runID, first.workContext?.runID)
    }

    func testObservedPlanBodiesRemainBudgetedAndRuntimeFailureKeepsErrorSemantics() async throws {
        let root = try root()
        let content = String(repeating: "Plan detail 🙂 ", count: 4000)
        let detail = try XCTUnwrap(agentRuntimeJSON(["steps": [["id": "step-1", "text": content, "status": "running"]]]))
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                for index in 0..<40 {
                    callback(.item(AgentChatItem(id: "plan-\(index)", kind: .tool, text: "Updated plan", detail: detail,
                        workContext: .init(itemType: "todo_list", sourceStatus: "running", planStatus: "active"))))
                }
                callback(.failure("Observed provider disconnect"))
            }
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .codex))
        let snapshot = try await sessions.handle(.send(session: session, text: "Retain my plan", model: nil))
        XCTAssertLessThanOrEqual(snapshot.items.reduce(0, { $0 + $1.transcriptByteCount }), 512 * 1024)
        let plans = snapshot.items.filter { $0.workContext?.itemType == "todo_list" }
        XCTAssertFalse(plans.isEmpty)
        XCTAssertTrue(plans.contains { $0.detail?.contains("[Earlier text truncated]") == true })
        XCTAssertTrue(plans.allSatisfy { ($0.detail?.utf8.count ?? 0) <= 16 * 1024 })
        let failure = try XCTUnwrap(snapshot.items.last { $0.workContext?.itemType == "error" })
        XCTAssertEqual(failure.text, "Codex couldn't finish this response: Observed provider disconnect",
                       "The headline is Tab's sentence with the provider's first line")
        XCTAssertEqual(failure.detail, "Observed provider disconnect", "The provider's own words are the diagnostic")
        XCTAssertEqual(failure.failure?.kind, .unknown)
        XCTAssertEqual(failure.failure?.recovery, .retry)
        XCTAssertEqual(snapshot.turns?.last?.failure, failure.failure, "The failed turn carries the same typed failure")
        XCTAssertEqual(failure.workContext?.sourceStatus, "failed")
        XCTAssertNotNil(failure.createdAt)
        XCTAssertNotNil(failure.workContext?.runID)
        try snapshot.validate()
        XCTAssertLessThan(try FrameEncoder.encode(Message.reply(RequestId(1), .agentChat(snapshot))).count, Limits.maxFrame)
    }

    func testLargeTypedToolMetadataIsBoundedWithoutDroppingItsRow() async throws {
        let root = try root()
        let large = String(repeating: "typed result 🙂 ", count: 8000)
        var change = AgentToolActivity(name: "Edit", status: .completed, presentation: .fileChange)
        change.fileChangeDetails = .init(fileName: "changed.swift", diff: large, operations: [
            .init(operation: "update", path: "changed.swift", oldPath: large)
        ])
        var search = AgentToolActivity(name: "Search", status: .completed, presentation: .fileSearch)
        search.fileSearchDetails = .init(pattern: "needle", results: (0..<100).map {
            .init(fileName: "file-\($0).swift", line: 12, preview: large)
        })
        var web = AgentToolActivity(name: "WebSearch", status: .completed, presentation: .webSearch)
        web.searchPatterns = ["query"]
        web.webResults = (0..<100).map { _ in .init(title: "Found", url: "https://example.com", snippet: large) }
        let tools = [change, search, web]
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                for (index, tool) in tools.enumerated() {
                    callback(.item(.init(id: "typed-\(index)", kind: .tool, text: tool.name ?? "Tool", tool: tool)))
                }
                callback(.status(.idle))
            }
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .codex))
        let snapshot = try await sessions.handle(.send(session: session, text: "Inspect typed results", model: nil))
        let retained = snapshot.items.filter { $0.id.hasPrefix("typed-") }
        XCTAssertEqual(retained.count, 3, "Large typed payloads must not remove the tool call itself")
        XCTAssertTrue(retained.allSatisfy { ($0.tool?.transcriptByteCount ?? Int.max) <= 32 * 1024 })
        XCTAssertEqual(retained.first?.tool?.fileChangeDetails?.fileName, "changed.swift")
        XCTAssertEqual(retained.dropFirst().first?.tool?.fileSearchDetails?.results?.first?.fileName, "file-0.swift")
        XCTAssertEqual(retained.last?.tool?.webResults?.first?.title, "Found")
        try snapshot.validate()
        XCTAssertLessThan(try FrameEncoder.encode(Message.reply(RequestId(1), .agentChat(snapshot))).count, Limits.maxFrame)
    }

    func testToolMetadataDuplicatesAreBudgetedAndLatestUserAndTurnSurviveOutputTrimming() async throws {
        let root = try root()
        let content = String(repeating: "🙂\0", count: 8000)
        let metadata = AgentToolActivity(name: "Bash", category: .command,
                                         input: String(repeating: "x", count: 20000), output: content, status: .completed,
                                         filePaths: (0..<50).map { "/project/\($0)/" + String(repeating: "p", count: 2000) },
                                         fileChanges: (0..<50).map { .init(path: "/project/\($0)", diff: content, kind: "edit") },
                                         urls: (0..<50).map { "https://example.com/\($0)/" + String(repeating: "u", count: 3000) })
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                for index in 0..<30 {
                    callback(.item(AgentChatItem(id: "tool-\(index)", kind: .tool, text: "Bash", detail: content, tool: metadata)))
                }
                for _ in 0..<20 { callback(.textDelta(id: "answer", text: "continued ")) }
                callback(.status(.idle))
            }
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        let snapshot = try await sessions.handle(.send(session: session, text: "keep this turn header", model: nil))
        XCTAssertLessThanOrEqual(snapshot.items.reduce(0, { $0 + $1.transcriptByteCount }), 512 * 1024)
        XCTAssertEqual(snapshot.items.first { $0.kind == .user }?.text, "keep this turn header")
        XCTAssertEqual(snapshot.turns?.first?.userItemID, snapshot.items.first { $0.kind == .user }?.id)
        XCTAssertNotNil(snapshot.turns?.first?.completedAt)
        let tools = snapshot.items.compactMap(\.tool)
        XCTAssertFalse(tools.isEmpty)
        XCTAssertTrue(tools.contains { $0.input?.hasPrefix("[Earlier text truncated]") == true })
        XCTAssertTrue(tools.contains { $0.output?.contains("[Tool metadata truncated]") == true })
        for tool in tools {
            XCTAssertLessThanOrEqual(tool.filePaths?.count ?? 0, 32)
            XCTAssertLessThanOrEqual(tool.fileChanges?.count ?? 0, 32)
            XCTAssertFalse(tool.output?.contains("�") == true)
            XCTAssertLessThanOrEqual(tool.output?.components(separatedBy: "[Tool metadata truncated]").count ?? 0, 2)
        }
        try snapshot.validate()
        let frame = try FrameEncoder.encode(Message.reply(RequestId(1), .agentChat(snapshot)))
        XCTAssertLessThan(frame.count, Limits.maxFrame)
    }

    /// A tool result used to arrive twice, as `detail` and `tool.output`, halving how many
    /// fit. Stored once, twice as many large reads stay in the conversation.
    func testToolBodiesAreStoredOnceAndDroppedItemsAreCountedAcrossTrimsAndRestarts() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let body = String(repeating: "r", count: 15 * 1024)
        func tool(_ index: Int) -> AgentChatItem {
            AgentChatItem(id: "read-\(index)", kind: .tool, text: "Read", detail: body,
                          tool: AgentToolActivity(name: "Read", category: .read, input: "{}", output: body, status: .completed))
        }
        let session = SessionId()
        var omitted = 0
        do {
            let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
                let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
            })
            _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
            _ = try await sessions.handle(.send(session: session, text: "read everything", model: nil))
            for index in 0..<40 { box.runtime?.callback(.item(tool(index))) }
            box.runtime?.callback(.status(.idle))
            let first = try await waitForQueue(sessions, session) { $0.status == .idle }
            let reads = first.items.filter { $0.kind == .tool }
            XCTAssertTrue(reads.allSatisfy { $0.detail == nil }, "The body is kept once, in the tool")
            XCTAssertTrue(reads.dropFirst().allSatisfy { $0.tool?.output == body }, "Only the oldest kept read may be clipped")
            XCTAssertGreaterThan(reads.count, 25, "Counted once, far more than 16 large reads fit")
            XCTAssertLessThanOrEqual(first.items.reduce(0) { $0 + $1.transcriptByteCount }, 512 * 1024)
            omitted = try XCTUnwrap(first.omittedItems)
            XCTAssertEqual(omitted, 40 - reads.count)
            // A second trim adds to the count rather than replacing it.
            _ = try await sessions.handle(.send(session: session, text: "again", model: nil))
            for index in 40..<60 { box.runtime?.callback(.item(tool(index))) }
            box.runtime?.callback(.status(.idle))
            let second = try await waitForQueue(sessions, session) { $0.status == .idle && $0.items.contains { $0.id == "read-59" } }
            XCTAssertGreaterThan(second.omittedItems ?? 0, omitted)
            omitted = second.omittedItems ?? 0
            sessions.shutdown()
        }
        let restarted = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in FakeAgentRuntime(callback) })
        defer { restarted.shutdown() }
        let reloaded = try await restarted.handle(.read(session: session))
        XCTAssertEqual(reloaded.omittedItems, omitted, "The count is saved with the conversation")
        // The dropped items are archived in order and come back a page at a time, newest first.
        guard case .earlier(let newest) = try await restarted.conversation(.earlier(session: session, before: nil, limit: 5)) else {
            return XCTFail("Expected earlier items")
        }
        XCTAssertEqual(newest.total, omitted)
        XCTAssertEqual(newest.items.count, 5)
        XCTAssertEqual(newest.start, omitted - 5)
        let oldestRetained = try XCTUnwrap(reloaded.items.first { $0.kind == .tool }?.id)
        let lastArchived = try XCTUnwrap(newest.items.last?.id)
        XCTAssertLessThan(Int(lastArchived.dropFirst(5)) ?? 99, Int(oldestRetained.dropFirst(5)) ?? 0)
        guard case .earlier(let first) = try await restarted.conversation(.earlier(session: session, before: newest.start, limit: 100)) else {
            return XCTFail("Expected earlier items")
        }
        XCTAssertEqual(first.start, 0)
        XCTAssertEqual(first.items.first?.id, "read-0", "Paging reaches the conversation's start")
        XCTAssertEqual(first.items.count + newest.items.count, omitted)
        XCTAssertNoThrow(try AgentConversationReply.earlier(first).validate())
    }

    /// T3: Find searches the archive with the app's semantics, page by page from the newest,
    /// returning candidates with their archive positions.
    func testArchiveSearchFindsCandidatesWithTheSharedSemanticsPageByPage() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        let body = String(repeating: "r", count: 15 * 1024)
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "read everything", model: nil))
        for index in 0..<40 {
            let output = index == 3 ? "Résumé of the archived needle\n" + body : body
            box.runtime?.callback(.item(AgentChatItem(id: "read-\(index)", kind: .tool, text: "Read",
                tool: AgentToolActivity(name: "Read", category: .read, input: "{}", output: output, status: .completed))))
        }
        box.runtime?.callback(.status(.idle))
        let idle = try await waitForQueue(sessions, session) { $0.status == .idle }
        XCTAssertGreaterThan(idle.omittedItems ?? 0, 4)
        guard case .archiveSearch(let page) = try await sessions.conversation(.searchEarlier(session: session, query: "resume NEEDLE",
                                                                                              before: nil)) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertNoThrow(try AgentConversationReply.archiveSearch(page).validate())
        XCTAssertEqual(page.items.map(\.id), ["read-3"], "Case and accents are ignored, as in the app")
        XCTAssertEqual(page.positions, [3])
        XCTAssertEqual(page.start, 0)
        XCTAssertEqual(page.total, idle.omittedItems)
        guard case .archiveSearch(let none) = try await sessions.conversation(.searchEarlier(session: session, query: "needle absent",
                                                                                              before: 3)) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertTrue(none.items.isEmpty)
        XCTAssertEqual(none.end, 3, "A search continues before the position it was given")
        XCTAssertThrowsError(try AgentConversationRequest.searchEarlier(session: session, query: "", before: nil).validate())
    }

    /// Claude repeats each assistant message at the end of a turn. One already trimmed
    /// must not come back at the end, out of order.
    /// Output kept only its last 16 KiB with no way to see the rest; a file read lost its start.
    func testLongToolOutputIsKeptWholeOnTheServerAndReadsKeepTheirStart() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "go", model: nil))
        let log = (0..<2000).map { "log line \($0)" }.joined(separator: "\n")
        let file = (0..<2000).map { "source line \($0)" }.joined(separator: "\n")
        box.runtime?.callback(.item(AgentChatItem(id: "bash", kind: .tool, text: "Bash",
            tool: .init(name: "Bash", category: .command, input: "make", output: log, status: .completed, presentation: .command))))
        box.runtime?.callback(.item(AgentChatItem(id: "read", kind: .tool, text: "Read",
            tool: .init(name: "Read", category: .read, input: "{}", output: file, status: .completed))))
        box.runtime?.callback(.status(.idle))
        let snapshot = try await waitForQueue(sessions, session) { $0.status == .idle }
        let bash = try XCTUnwrap(snapshot.items.first { $0.id == "bash" }?.tool)
        let read = try XCTUnwrap(snapshot.items.first { $0.id == "read" }?.tool)
        XCTAssertEqual(bash.fullOutputBytes, log.utf8.count)
        XCTAssertLessThanOrEqual(bash.output?.utf8.count ?? .max, 16 * 1024)
        XCTAssertTrue(bash.output?.contains("log line 1999") == true, "A command keeps its end")
        XCTAssertTrue(read.output?.hasPrefix("source line 0\n") == true, "A read keeps its start")
        try await Task.sleep(for: .milliseconds(50))
        guard case .toolOutput(let whole) = try await sessions.conversation(.toolOutput(session: session, item: "bash")) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertEqual(whole.text, log)
        do {
            _ = try await sessions.conversation(.toolOutput(session: session, item: "nothing"))
            XCTFail("Only kept outputs can be read")
        } catch {}
    }

    func testRepeatedMessagesOnlyUpdateItemsTheConversationStillHolds() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "hello", model: nil))
        box.runtime?.callback(.item(AgentChatItem(id: "kept", kind: .assistant, text: "Draft", isComplete: false)))
        box.runtime?.callback(.itemUpdate(AgentChatItem(id: "kept", kind: .assistant, text: "Final")))
        box.runtime?.callback(.itemUpdate(AgentChatItem(id: "trimmed", kind: .assistant, text: "Gone")))
        box.runtime?.callback(.status(.idle))
        let snapshot = try await waitForQueue(sessions, session) { $0.status == .idle }
        XCTAssertEqual(snapshot.items.first { $0.id == "kept" }?.text, "Final")
        XCTAssertFalse(snapshot.items.contains { $0.id == "trimmed" })
    }

    /// An incremental read applied to the client's snapshot gives exactly the full read,
    /// through appends, streamed text and items trimmed away.
    func testIncrementalReadsMatchFullReadsThroughAppendsStreamingAndTrims() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        var held = try await sessions.handle(.send(session: id, text: "start", model: nil))
        func step(_ change: () -> Void, file: StaticString = #filePath, line: UInt = #line) async throws {
            change()
            try await Task.sleep(for: .milliseconds(20))
            let full = try await sessions.handle(.read(session: id))
            guard case .delta(let delta) = try await sessions.conversation(.readSince(session: id, revision: held.revision)) else {
                return XCTFail("Unexpected reply", file: file, line: line)
            }
            XCTAssertLessThan(delta.snapshot.items.count, max(2, full.items.count), "Only changed items travel", file: file, line: line)
            let applied = try XCTUnwrap(delta.applied(to: held), file: file, line: line)
            XCTAssertEqual(applied, full, file: file, line: line)
            held = applied
        }
        try await step { box.runtime?.callback(.item(AgentChatItem(id: "a1", kind: .assistant, text: "Hel", isComplete: false))) }
        try await step { box.runtime?.callback(.textDelta(id: "a1", text: "lo")) }
        try await step {
            for index in 0..<520 { box.runtime?.callback(.item(AgentChatItem(id: "t\(index)", kind: .tool, text: "Read", isComplete: true))) }
        }
        XCTAssertGreaterThan(held.omittedItems ?? 0, 0, "The trim removed the oldest items")
        try await step { box.runtime?.callback(.status(.idle)) }
        guard case .delta(let unchanged) = try await sessions.conversation(.readSince(session: id, revision: held.revision)) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertTrue(unchanged.snapshot.items.isEmpty)
        XCTAssertEqual(unchanged.applied(to: held), held)
    }

    func testIncrementalReadAfterARestartSendsEverything() async throws {
        let root = try root()
        let id = SessionId()
        var held: AgentChatSnapshot
        do {
            let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in FakeAgentRuntime(callback) })
            _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
            held = try await sessions.handle(.send(session: id, text: "start", model: nil))
            sessions.shutdown()
        }
        let restarted = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in FakeAgentRuntime(callback) })
        defer { restarted.shutdown() }
        let full = try await restarted.handle(.read(session: id))
        held.revision = full.revision - 1
        guard case .delta(let delta) = try await restarted.conversation(.readSince(session: id, revision: held.revision)) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertEqual(delta.snapshot.items.map(\.id), full.items.map(\.id), "Unknown history means every item is sent")
    }

    func testStopWhileInitialAccessConfigurationIsPendingCannotSubmitLater() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let gate = AgentSubmissionGate()
        let configuring = expectation(description: "initial access is pending")
        let configured = expectation(description: "old access operation finishes")
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onAccess = { _ in
                configuring.fulfill()
                await gate.wait()
                configured.fulfill()
            }
            runtime.onSend = { XCTFail("A cancelled startup must not send after configuration resumes") }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, repository: RepositoryId(), provider: .claude))
        let sending = Task { try await sessions.handle(.send(session: session, text: "cancel before launch", model: nil)) }
        await fulfillment(of: [configuring], timeout: 2)
        let stopped = try await sessions.handle(.interrupt(session: session))
        XCTAssertEqual(stopped.status, .idle)
        let submitted = try await sending.value
        XCTAssertEqual(submitted, stopped)
        await gate.release()
        await fulfillment(of: [configured], timeout: 2)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(box.runtime?.models.count, 0)
        let read = try await sessions.handle(.read(session: session))
        // Only the turn's recording status may arrive since: this folder isn't in Git.
        var expected = stopped
        expected.revision = read.revision
        expected.turns = stopped.turns?.map { turn in
            var turn = turn
            turn.checkpointStatus = read.turns?.first { $0.userItemID == turn.userItemID }?.checkpointStatus
            return turn
        }
        XCTAssertEqual(read, expected)
        XCTAssertNil(read.providerSession)
    }

    func testSocketDisconnectDoesNotCloseConversationAndRestartCanReadIt() throws {
        let fixture = try CoreTestServer()
        let first = try fixture.connect()
        let session = SessionId()
        let reply = try first.request(.agentChat(.create(session: session, repository: first.home(), provider: .codex)))
        guard case .agentChat(let original) = reply else { return XCTFail("Expected snapshot") }
        first.close()
        let second = try fixture.connect()
        XCTAssertEqual(try second.request(.agentChat(.read(session: session))), .agentChat(original))
        XCTAssertEqual(try second.request(.stopServer(force: false)), .serverBusy)
        XCTAssertEqual(try second.request(.stopServerIfIdle), .serverBusy)
        try fixture.restart()
        let reconnected = try fixture.connect()
        XCTAssertEqual(try reconnected.request(.agentChat(.read(session: session))), .agentChat(original))
        guard case .agentChat(let closed) = try reconnected.request(.agentChat(.close(session: session))) else {
            return XCTFail("Expected closed snapshot")
        }
        XCTAssertEqual(closed.status, .closed)
    }
}

extension AgentSessionsTests {
    private func waitForQueue(_ sessions: AgentSessions, _ id: SessionId,
                              until predicate: (AgentChatSnapshot) -> Bool) async throws -> AgentChatSnapshot {
        for _ in 0..<300 {
            let snapshot = try await sessions.handle(.read(session: id))
            if predicate(snapshot) { return snapshot }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AgentRuntimeError("Queue did not settle")
    }

    func testDurableQueueDeduplicationEditOrderingStopAndResume() async throws {
        let root = try root()
        let box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); runtime.onSteer = {}; box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        let first = AgentPrompt(text: "First", model: nil, effort: nil, provider: .codex, planMode: false)
        _ = try await sessions.handle(.submit(session: id, prompt: first))
        _ = try await waitForQueue(sessions, id) { $0.status == .working && $0.queuedPrompts?.isEmpty == true }
        _ = try await sessions.handle(.submit(session: id, prompt: first))
        XCTAssertEqual(box.runtime?.models.count, 1)
        let second = AgentPrompt(text: "Second", model: nil, effort: nil, provider: .codex, planMode: false)
        let third = AgentPrompt(text: "Third", model: nil, effort: nil, provider: .codex, planMode: false)
        _ = try await sessions.handle(.submit(session: id, prompt: second))
        _ = try await sessions.handle(.submit(session: id, prompt: third))
        let moved = try await sessions.handle(.moveQueued(session: id, id: third.id, beforeID: second.id, expectedRevision: 0))
        XCTAssertEqual(moved.queuedPrompts?.map(\.id), [third.id, second.id])
        let edited = try await sessions.handle(.editQueued(session: id, id: third.id, text: "Edited third", expectedRevision: 1))
        XCTAssertEqual(edited.queuedPrompts?.first?.text, "Edited third")
        do { _ = try await sessions.handle(.removeQueued(session: id, id: third.id, expectedRevision: 1)); XCTFail("Stale removal must fail") } catch {}
        let stopped = try await sessions.handle(.interrupt(session: id))
        XCTAssertEqual(stopped.queuePaused, true)
        XCTAssertEqual(stopped.queuedPrompts?.count, 2)
        XCTAssertEqual(box.runtime?.models.count, 1)
        _ = try await sessions.handle(.resumeQueue(session: id))
        let resumed = try await waitForQueue(sessions, id) { $0.status == .working && $0.queuedPrompts?.count == 1 }
        XCTAssertEqual(resumed.items.last { $0.kind == .user }?.text, "Edited third")
        box.runtime?.callback(.status(.idle))
        let drained = try await waitForQueue(sessions, id) { $0.status == .working && $0.queuedPrompts?.isEmpty == true }
        XCTAssertEqual(drained.items.filter { $0.kind == .user }.map(\.text), ["First", "Edited third", "Second"])
        XCTAssertEqual(box.runtime?.models.count, 3)
    }

    /// Claude's answer to a finished background agent used to stream while the
    /// conversation stayed idle, with no turn and Stop disabled.
    func testTurnTheProviderBeginsItselfIsRecordedAndKeepsTheQueueWaiting() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.submit(session: id, prompt: AgentPrompt(text: "Launch", model: nil, effort: nil,
                                                                               provider: .claude, planMode: false)))
        _ = try await waitForQueue(sessions, id) { $0.status == .working && $0.queuedPrompts?.isEmpty == true }
        box.runtime?.callback(.subagents([AgentSubagent(id: "a1", toolUseID: "toolu_agent", description: "bg probe", background: true)]))
        box.runtime?.callback(.subagentSteps(toolUseID: "toolu_agent", items: [AgentChatItem(id: "step", kind: .assistant, text: "DONE")]))
        box.runtime?.callback(.status(.idle))
        let idle = try await waitForQueue(sessions, id) { $0.status == .idle }
        XCTAssertEqual(idle.subagents?.first?.steps, 1)
        guard case .subagentSteps(let steps) = try await sessions.conversation(.subagentSteps(session: id, toolUseID: "toolu_agent")) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertEqual(steps.items.map(\.text), ["DONE"])

        box.runtime?.callback(.providerTurn(reason: "Background agent “bg probe” finished"))
        box.runtime?.callback(.item(AgentChatItem(id: "answer", kind: .assistant, text: "It finished.", isComplete: false)))
        let working = try await waitForQueue(sessions, id) { $0.status == .working }
        let anchor = try XCTUnwrap(working.items.last { $0.kind == .user })
        XCTAssertTrue(anchor.isProviderTurn)
        XCTAssertEqual(working.turns?.last?.userItemID, anchor.id)
        XCTAssertNil(working.turns?.last?.completedAt)
        XCTAssertNoThrow(try working.validate(), "Older apps validate turns against user rows")
        // A prompt sent now waits in the queue; the provider's turn is not interrupted.
        _ = try await sessions.handle(.submit(session: id, prompt: AgentPrompt(text: "Next", model: nil, effort: nil,
                                                                               provider: .claude, planMode: false)))
        let queued = try await sessions.handle(.read(session: id))
        XCTAssertEqual(queued.queuedPrompts?.map(\.text), ["Next"])
        XCTAssertEqual(box.runtime?.models.count, 1)
        box.runtime?.callback(.status(.idle))
        let next = try await waitForQueue(sessions, id) { $0.status == .working && $0.queuedPrompts?.isEmpty == true }
        XCTAssertNotNil(next.turns?.first { $0.userItemID == anchor.id }?.completedAt)
        XCTAssertEqual(next.items.filter { $0.kind == .user && !$0.isProviderTurn }.map(\.text), ["Launch", "Next"])
    }

    func testRestartAndProviderChangesSayWhichRunningAgentsStopped() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let id = SessionId()
        do {
            let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
                let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
            })
            _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
            _ = try await sessions.handle(.send(session: id, text: "Launch", model: nil))
            box.runtime?.callback(.subagents([AgentSubagent(id: "a1", description: "one", background: true),
                                              AgentSubagent(id: "a2", description: "two", background: true)]))
            box.runtime?.callback(.status(.idle))
            _ = try await waitForQueue(sessions, id) { $0.status == .idle && $0.subagents?.count == 2 }
            sessions.shutdown()
        }
        let restarted = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            FakeAgentRuntime(callback)
        })
        defer { restarted.shutdown() }
        let snapshot = try await restarted.handle(.read(session: id))
        XCTAssertNil(snapshot.subagents)
        XCTAssertTrue(snapshot.items.contains { $0.kind == .notice && $0.text == "Stopped 2 running agents because the server restarted." })
    }

    func testSubmitWhileIdleRepliesWithTheMessageAlreadyInTheConversation() async throws {
        let root = try root()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = { try await Task.sleep(for: .seconds(30)) } // A slow provider startup.
            return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        let prompt = AgentPrompt(text: "Hello", model: nil, effort: nil, provider: .claude, planMode: false)
        let reply = try await sessions.handle(.submit(session: id, prompt: prompt))
        XCTAssertEqual(reply.status, .working)
        XCTAssertEqual(reply.items.last { $0.kind == .user }?.text, "Hello",
                       "The reply must not leave the message only in the queue while the provider starts")
        XCTAssertEqual(reply.queuedPrompts?.allSatisfy { $0.state == .delivering }, true)
    }

    func testNewMessageAfterStopResumesTheQueueAndSendsAtOnce() async throws {
        let root = try root()
        let box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.handle(.submit(session: id, prompt: AgentPrompt(text: "First", model: nil, effort: nil,
                                                                               provider: .codex, planMode: false)))
        _ = try await waitForQueue(sessions, id) { $0.status == .working && $0.queuedPrompts?.isEmpty == true }
        let held = AgentPrompt(text: "Later", model: nil, effort: nil, provider: .codex, planMode: false)
        _ = try await sessions.handle(.submit(session: id, prompt: held))
        let stopped = try await sessions.handle(.interrupt(session: id))
        XCTAssertEqual(stopped.status, .idle)
        XCTAssertEqual(stopped.queuePaused, true)
        XCTAssertEqual(stopped.queuedPrompts?.map(\.text), ["Later"])
        let next = AgentPrompt(text: "Carry on", model: nil, effort: nil, provider: .codex, planMode: false)
        _ = try await sessions.handle(.submit(session: id, prompt: next))
        let resumed = try await waitForQueue(sessions, id) { $0.status == .working && $0.queuedPrompts?.count == 1 }
        XCTAssertNotEqual(resumed.queuePaused, true)
        XCTAssertEqual(resumed.items.filter { $0.kind == .user }.map(\.text), ["First", "Carry on"],
                       "The new message goes ahead of the prompt the stop held")
        box.runtime?.callback(.status(.idle))
        let drained = try await waitForQueue(sessions, id) { $0.status == .working && $0.queuedPrompts?.isEmpty == true }
        XCTAssertEqual(drained.items.filter { $0.kind == .user }.map(\.text), ["First", "Carry on", "Later"])
    }

    func testStopAfterTheTurnFinishedOnlyHoldsTheQueue() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onInterrupt = { XCTFail("An idle agent has nothing to interrupt") }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.handle(.send(session: id, text: "First", model: nil))
        box.runtime?.callback(.status(.idle))
        let finished = try await waitForQueue(sessions, id) { $0.status == .idle }
        let stopped = try await sessions.handle(.interrupt(session: id))
        XCTAssertEqual(stopped.status, .idle)
        XCTAssertEqual(stopped.queuePaused, true)
        XCTAssertEqual(stopped.items, finished.items, "A stop that races the end of a turn adds no notice")
        XCTAssertEqual(stopped.turns?.last?.outcome, .completed)
    }

    func testStopWhenTheRuntimeHasNoTurnToInterruptKeepsTheConversation() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            // As Codex does before a compaction reports its turn.
            runtime.onInterrupt = { callback(.status(.closed)) }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.handle(.send(session: id, text: "/compact", model: nil))
        let first = try XCTUnwrap(box.runtime)
        _ = try await sessions.handle(.interrupt(session: id))
        let stopped = try await waitForQueue(sessions, id) { $0.status != .working }
        XCTAssertEqual(stopped.status, .idle, "Stopping must not end the conversation")
        XCTAssertEqual(stopped.turns?.last?.outcome, .interrupted)
        let next = try await sessions.handle(.send(session: id, text: "Carry on", model: nil))
        XCTAssertEqual(next.status, .working)
        XCTAssertFalse(first === box.runtime)
    }

    func testNewMessageAfterFailureStartsANewTurn() async throws {
        let root = try root()
        let box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.handle(.send(session: id, text: "First", model: nil))
        let first = try XCTUnwrap(box.runtime)
        first.callback(.failure("Provider crashed"))
        let failed = try await waitForQueue(sessions, id) { $0.status == .failed }
        XCTAssertEqual(failed.queuePaused, true)
        _ = try await sessions.handle(.submit(session: id, prompt: AgentPrompt(text: "Try again", model: nil, effort: nil,
                                                                               provider: .codex, planMode: false)))
        let retried = try await waitForQueue(sessions, id) { $0.status == .working && $0.queuedPrompts?.isEmpty == true }
        XCTAssertEqual(retried.items.last { $0.kind == .user }?.text, "Try again")
        XCTAssertFalse(first === box.runtime, "A failed provider is replaced, resuming its conversation")
    }

    func testQueueStorageFailureDoesNotDeliverAndRetainsPrompt() async throws {
        let root = try root()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            XCTFail("A queue that cannot be saved must never launch a provider")
            return FakeAgentRuntime(callback)
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        try Data("block directory creation".utf8).write(to: root.appendingPathComponent("inbox"))
        let prompt = AgentPrompt(text: "Keep this", model: nil, effort: nil, provider: .codex, planMode: false)
        do { _ = try await sessions.handle(.submit(session: id, prompt: prompt)); XCTFail("Must report storage failure") } catch {}
        let state = try await sessions.handle(.read(session: id))
        XCTAssertEqual(state.queuePaused, true)
        XCTAssertEqual(state.queuedPrompts?.first?.text, "Keep this")
    }

    func testRestartPreservesQueueWithoutAutomaticallyExecutingIt() async throws {
        let root = try root()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in FakeAgentRuntime(callback) })
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.handle(.send(session: id, text: "Busy", model: nil))
        let prompt = AgentPrompt(text: "After restart", model: nil, effort: nil, provider: .codex, planMode: false)
        _ = try await sessions.handle(.submit(session: id, prompt: prompt))
        sessions.shutdown()
        let restored = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            XCTFail("Recovery must not execute queued prompts")
            return FakeAgentRuntime(callback)
        })
        defer { restored.shutdown() }
        let snapshot = try await restored.handle(.read(session: id))
        XCTAssertEqual(snapshot.queuePaused, true)
        XCTAssertEqual(snapshot.queuedPrompts?.map(\.id), [prompt.id])
        let duplicate = try await restored.handle(.submit(session: id, prompt: prompt))
        XCTAssertEqual(duplicate.queuedPrompts?.count, 1)
        let closed = try await restored.handle(.close(session: id))
        XCTAssertTrue(closed.queuedPrompts?.isEmpty == true)
    }
}

extension AgentSessionsTests {
    func testSendNowSteersOnceAndStaleSecondClickCannotDeliverAgain() async throws {
        let root = try root()
        let steers = AgentEventCount()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); runtime.onSteer = { steers.increment() }; return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.handle(.send(session: id, text: "Work", model: nil))
        let prompt = AgentPrompt(text: "Change direction", model: nil, effort: nil, provider: .codex, planMode: false)
        _ = try await sessions.handle(.submit(session: id, prompt: prompt))
        _ = try await sessions.handle(.deliverQueued(session: id, id: prompt.id, expectedRevision: 0))
        do { _ = try await sessions.handle(.deliverQueued(session: id, id: prompt.id, expectedRevision: 0)); XCTFail("Duplicate delivery must be rejected") } catch {}
        let final = try await waitForQueue(sessions, id) { $0.queuedPrompts?.isEmpty == true }
        XCTAssertEqual(steers.count, 1)
        XCTAssertEqual(final.items.filter { $0.kind == .user }.map(\.text), ["Work", "Change direction"])
        _ = try await sessions.handle(.submit(session: id, prompt: prompt))
        XCTAssertEqual(steers.count, 1)
    }

    func testLargePendingQuestionSurvivesTranscriptTrimmingAndAnswerRetryIsIdempotent() async throws {
        let root = try root()
        let box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.handle(.send(session: id, text: "Start", model: nil))
        let form = AgentQuestionnaire(questions: [.init(id: "choice", title: "Choose", options: [.init(label: "A", description: String(repeating: "details ", count: 700))])])
        box.runtime?.callback(.item(.init(id: "questions", kind: .approval, text: "Questions", isComplete: false, questionnaire: form)))
        box.runtime?.callback(.status(.waiting))
        for i in 0..<600 { box.runtime?.callback(.item(.init(id: "overflow-\(i)", kind: .assistant, text: String(repeating: "x", count: 3000)))) }
        let state = try await waitForQueue(sessions, id) { $0.items.contains { $0.id == "overflow-599" } }
        XCTAssertEqual(state.items.first { $0.id == "questions" }?.questionnaire, form)
        XCTAssertNoThrow(try state.validate())
        box.runtime?.callback(.item(.init(id: "questions", kind: .approval, text: "Answered")))
        _ = try await waitForQueue(sessions, id) { $0.items.first { $0.id == "questions" }?.isComplete == true }
        let repeated = try await sessions.handle(.answer(session: id, request: "questions", answers: ["choice": ["A"]], cancelled: false))
        XCTAssertEqual(repeated.items.first { $0.id == "questions" }?.text, "Answered")
    }

    func testScopedGrantsLastTheSessionAndOldWholeToolGrantsOfCommandsEnd() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let factory: AgentSessions.Factory = { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                callback(.item(AgentChatItem(id: "bash", kind: .approval, text: "Bash", isComplete: false)))
                callback(.item(AgentChatItem(id: "question", kind: .approval, text: "AskUserQuestion", isComplete: false)))
                callback(.status(.waiting))
            }
            box.install(runtime)
            return runtime
        }
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "hello", model: nil))
        do {
            _ = try await sessions.handle(.approve(session: id, request: "question", allow: true, always: true))
            XCTFail("A question is never allowed for the rest of the conversation")
        } catch {}
        _ = try await sessions.handle(.approve(session: id, request: "bash", allow: true, always: true))
        // The runtime reports how far the grant reaches: here one command.
        box.runtime?.callback(.approvalGrant(AgentApprovalGrant(tool: "Bash", rule: "ls")))
        _ = try await sessions.handle(.setAccess(session: id, mode: .standard))
        try await waitUntil { box.runtime?.grants == [AgentApprovalGrant(tool: "Bash", rule: "ls")] }
        sessions.shutdown()

        // A record from a build that granted whole tools, Bash among them.
        let file = root.appendingPathComponent(id.description + ".json")
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        saved["alwaysAllowedTools"] = ["Bash", "Read"]
        try JSONSerialization.data(withJSONObject: saved).write(to: file)

        let restored = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        defer { restored.shutdown() }
        let reopened = try await restored.handle(.send(session: id, text: "again", model: nil))
        try await waitUntil { box.runtime?.grants != nil }
        XCTAssertEqual(box.runtime?.grants, [AgentApprovalGrant(tool: "Read")],
                       "a scoped grant lasts the session; an old whole-tool grant of Bash is dropped, and Read's is kept")
        XCTAssertTrue(reopened.items.contains { $0.text.hasPrefix("Always Allow for Bash no longer applies") })
        _ = try await restored.handle(.setAccess(session: id, mode: .ask))
        try await waitUntil { box.runtime?.grants == [] }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition never held")
    }

    /// T1 and T5: an agent's steps publish a content revision when they change in place,
    /// survive the provider and the server, keep older steps in pages up to a retention
    /// limit that is counted, and go with the conversation.
    func testChildStepsRevisePersistPageAndGoWithTheirConversation() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let id = SessionId(), repository = RepositoryId()
        func step(_ index: Int) -> AgentChatItem { AgentChatItem(id: "s\(index)", kind: .assistant, text: "Step \(index)") }
        do {
            let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
                let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
            })
            _ = try await sessions.handle(.create(session: id, repository: repository, provider: .claude))
            _ = try await sessions.handle(.send(session: id, text: "Launch", model: nil))
            let agent = AgentSubagent(id: "a1", toolUseID: "toolu_child", description: "Audit")
            box.runtime?.callback(.subagents([agent]))
            var tool = AgentChatItem(id: "t1", kind: .tool, text: "Bash", isComplete: false,
                                     tool: .init(name: "Bash", category: .command, input: "ls", status: .running))
            box.runtime?.callback(.subagentSteps(toolUseID: "toolu_child", items: [tool]))
            let first = try await waitForQueue(sessions, id) { $0.subagents?.first?.stepsRevision != nil }
            let r1 = try XCTUnwrap(first.subagents?.first?.stepsRevision)
            // The running tool becomes a completed one: same ID, same count.
            tool.isComplete = true
            tool.tool?.status = .completed
            tool.tool?.output = "Package.swift"
            box.runtime?.callback(.subagentSteps(toolUseID: "toolu_child", items: [tool]))
            let second = try await waitForQueue(sessions, id) { ($0.subagents?.first?.stepsRevision ?? 0) > r1 }
            XCTAssertEqual(second.subagents?.first?.steps, 1, "The count didn't change; the revision did")
            guard case .subagentSteps(let live) = try await sessions.conversation(.subagentSteps(session: id, toolUseID: "toolu_child")) else {
                return XCTFail("Unexpected reply")
            }
            XCTAssertEqual(live.items.first?.tool?.output, "Package.swift")
            XCTAssertEqual(live.revision, second.subagents?.first?.stepsRevision)

            // The kept window rolls over three times; the archive keeps 1000 and counts the rest.
            box.runtime?.callback(.subagentSteps(toolUseID: "toolu_child", items: (0..<600).map(step)))
            box.runtime?.callback(.subagentSteps(toolUseID: "toolu_child", items: (600..<1200).map(step)))
            box.runtime?.callback(.subagentSteps(toolUseID: "toolu_child", items: (1200..<1300).map(step)))
            let rolled = try await waitForQueue(sessions, id) { $0.subagents?.first?.steps == 100 }
            XCTAssertGreaterThan(rolled.subagents?.first?.stepsRevision ?? 0, second.subagents?.first?.stepsRevision ?? 0)
            var finished = agent
            finished.status = .completed
            box.runtime?.callback(.subagents([finished]))
            box.runtime?.callback(.status(.idle))
            _ = try await waitForQueue(sessions, id) { $0.status == .idle }
            sessions.shutdown()
        }

        let restarted = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            FakeAgentRuntime(callback)
        })
        guard case .subagentSteps(let saved) = try await restarted.conversation(.subagentSteps(session: id, toolUseID: "toolu_child")) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertEqual(saved.items.map(\.id), (1200..<1300).map { "s\($0)" }, "A completed agent reopens after a restart")
        XCTAssertNil(saved.unavailable)
        XCTAssertEqual(saved.earlierSteps, 1000)
        XCTAssertEqual(saved.omittedSteps, 201, "Steps past the retention limit are counted")
        XCTAssertNoThrow(try AgentConversationReply.subagentSteps(saved).validate())
        guard case .earlier(let page) = try await restarted.conversation(.subagentEarlier(session: id, toolUseID: "toolu_child",
                                                                                          before: nil, limit: 100)) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertEqual(page.start, 900)
        XCTAssertEqual(page.total, 1000)
        XCTAssertEqual(page.items.first?.id, "s899", "The archive holds the oldest steps in order")
        guard case .earlier(let oldest) = try await restarted.conversation(.subagentEarlier(session: id, toolUseID: "toolu_child",
                                                                                            before: 2, limit: 100)) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertEqual(oldest.items.map(\.id), ["t1", "s0"])
        XCTAssertEqual(oldest.items.first?.tool?.status, .completed)
        // An agent from before steps were saved.
        guard case .subagentSteps(let old) = try await restarted.conversation(.subagentSteps(session: id, toolUseID: "toolu_old")) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertEqual(old.unavailable, true)
        XCTAssertTrue(old.items.isEmpty)

        // Clearing in place moves the steps to the archived conversation.
        let current = try await restarted.handle(.read(session: id))
        let archive = SessionId()
        let cleared = try await restarted.handle(.clear(session: id, archive: archive, expectedRevision: current.revision))
        XCTAssertEqual(cleared.resetID, archive)
        guard case .subagentSteps(let moved) = try await restarted.conversation(.subagentSteps(session: archive, toolUseID: "toolu_child")),
              case .subagentSteps(let fresh) = try await restarted.conversation(.subagentSteps(session: id, toolUseID: "toolu_child")) else {
            return XCTFail("Unexpected reply")
        }
        XCTAssertEqual(moved.items.count, 100)
        XCTAssertEqual(fresh.unavailable, true, "The cleared conversation starts without them")

        // A conversation's cleanup removes its agents' steps: when its chosen retention runs out.
        guard case .conversation = try await restarted.conversation(.setRetention(session: archive, retention: .init(deleteAfterDays: 7))) else {
            return XCTFail("Unexpected reply")
        }
        _ = try await restarted.handle(.close(session: archive))
        restarted.shutdown()
        let folder = root.appendingPathComponent("subagents/" + archive.description, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        let later = Date().addingTimeInterval(8 * 86_400)
        let pruned = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, clock: { later },
                                       factory: { _, _, _, callback in FakeAgentRuntime(callback) })
        pruned.shutdown()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testImportedImagesBecomeAttachmentsAndTurnsAreTimed() async throws {
        let root = try root()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in FakeAgentRuntime(callback) })
        defer { sessions.shutdown() }
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var saved = AgentHistoryTranscript(items: [
            AgentChatItem(id: "u1", kind: .user, text: "What is this?", createdAt: start, updatedAt: start),
            AgentChatItem(id: "a1", kind: .assistant, text: "A logo.", createdAt: start.addingTimeInterval(7), updatedAt: start.addingTimeInterval(7)),
        ])
        saved.images["u1"] = [AgentChatAttachment(id: "img", name: "Image 1.png", mimeType: "image/png", data: png)]
        let request = AgentHistoryImport(session: SessionId(), repository: RepositoryId(), provider: .claude, providerSession: "claude-1")
        let imported = try await sessions.importHistory(request, transcript: { [saved] _ in saved })
        let descriptor = try XCTUnwrap(imported.items.first?.attachments?.first)
        XCTAssertEqual(descriptor.mimeType, "image/png")
        let reply = try await sessions.attachment(.init(session: request.session, item: "u1", attachment: descriptor.id))
        XCTAssertEqual(reply.attachment.data, png)
        XCTAssertEqual(imported.turns?.first.map { $0.completedAt?.timeIntervalSince($0.startedAt) }, 7)
        XCTAssertNoThrow(try imported.validate())
    }
}

extension AgentSessionsTests {
    func testClearTransfersAttachmentsOutputsAndCheckpointOwnershipToArchive() async throws {
        let storage = try root(), repo = try GitTestRepo(commit: false)
        try repo.write("file.txt", "before\n")
        try repo.commit("initial")
        let directory = repo.path
        let output = String(repeating: "Tool output\n", count: 3000)
        let sessions = try AgentSessions(root: storage, repositoryDirectory: { _ in directory }, factory: { _, _, _, callback in
            SkillCaptureRuntime(callback) {
                try "after\n".write(toFile: directory + "/file.txt", atomically: true, encoding: .utf8)
                callback(.item(.init(id: "read", kind: .tool, text: "Read", tool: .init(name: "Read", category: .read, output: output, status: .completed))))
            }
        })
        let id = SessionId(), archive = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        let attachment = AgentChatAttachment(id: "notes", name: "notes.txt", mimeType: "text/plain", data: Data("Notes".utf8))
        _ = try await sessions.handle(.send(session: id, text: "Change this file", model: nil, attachments: [attachment]))
        let old = try await waitForQueue(sessions, id) { $0.status == .idle && $0.turns?.first?.checkpoint != nil }
        let checkpoint = try XCTUnwrap(old.turns?.first?.checkpoint)
        let user = try XCTUnwrap(old.items.first(where: { $0.kind == .user }))
        let recordData = try Data(contentsOf: storage.appendingPathComponent("checkpoints/\(id)/\(checkpoint.id).json"))
        let record = try JSONDecoder().decode(AgentCheckpointRecord.self, from: recordData)
        _ = try await sessions.handle(.clear(session: id, archive: archive, expectedRevision: old.revision))
        for folder in ["attachments", "outputs", "checkpoints"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: storage.appendingPathComponent("\(folder)/\(id)").path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: storage.appendingPathComponent("\(folder)/\(archive)").path))
        }
        _ = try await sessions.handle(.send(session: id, text: "A new conversation", model: nil))
        sessions.shutdown()
        // Simulate a crash between committing the clear and retiring an old
        // checkpoint file. Startup must not mistake its refs for orphaned refs.
        let duplicate = storage.appendingPathComponent("checkpoints/\(id)/\(checkpoint.id).json")
        try FileManager.default.createDirectory(at: duplicate.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The crash leaves the original bytes behind; JSON key order isn't stable across encodes.
        try FileManager.default.copyItem(at: storage.appendingPathComponent("checkpoints/\(archive)/\(checkpoint.id).json"), to: duplicate)
        let restored = try AgentSessions(root: storage, repositoryDirectory: { _ in directory })
        defer { restored.shutdown() }
        let file = try await restored.attachment(.init(session: archive, item: user.id, attachment: attachment.id))
        XCTAssertEqual(file.attachment.data, attachment.data)
        guard case .toolOutput(let saved) = try await restored.conversation(.toolOutput(session: archive, item: "read")) else { return XCTFail("Missing archived output") }
        XCTAssertEqual(saved.text, output)
        let diff = try await restored.checkpoint(.init(session: archive, checkpoint: checkpoint.id, path: "file.txt"))
        XCTAssertTrue(diff.diff?.rows.contains { $0.text == "+after" } == true)
        XCTAssertEqual(try GitTestRepo.git(directory, "rev-parse", record.before.reference).trimmingCharacters(in: .whitespacesAndNewlines), record.before.tree)
        XCTAssertEqual(try GitTestRepo.git(directory, "rev-parse", record.after.reference).trimmingCharacters(in: .whitespacesAndNewlines), record.after.tree)
    }

    func testClearArchivesInPlaceAndFencesOldRuntimeAcrossRestart() async throws {
        let root = try root(), box = AgentRuntimeBox(), resumes = AgentRuntimeResumes()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, resume, callback in
            resumes.append(resume)
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        let id = SessionId(), archive = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.setNativePermissionMode(.auto, session: id)
        _ = try await sessions.handle(.send(session: id, text: "Keep my history", model: nil))
        let old = try XCTUnwrap(box.runtime)
        old.callback(.status(.idle))
        let previous = try await waitForQueue(sessions, id) { $0.status == .idle }
        let cleared = try await sessions.handle(.clear(session: id, archive: archive, expectedRevision: previous.revision))
        XCTAssertEqual(cleared.session, id)
        XCTAssertEqual(cleared.resetID, archive)
        XCTAssertEqual(cleared.nativePermissionMode, .auto)
        XCTAssertNil(cleared.providerSession)
        XCTAssertTrue(cleared.items.isEmpty)
        let saved = try await sessions.handle(.read(session: archive))
        XCTAssertEqual(saved.items.map(\.text), previous.items.map(\.text))
        let resent = try await sessions.handle(.clear(session: id, archive: archive, expectedRevision: previous.revision))
        XCTAssertEqual(resent, cleared)
        old.callback(.item(.init(kind: .assistant, text: "Late old output")))
        _ = try await sessions.handle(.send(session: id, text: "Fresh context", model: nil))
        XCTAssertNil(resumes.values.last ?? nil)
        let current = try await sessions.handle(.read(session: id))
        XCTAssertFalse(current.items.contains { $0.text == "Late old output" })
        sessions.shutdown()
        let reloaded = try AgentSessions(root: root, repositoryDirectory: { _ in root.path })
        defer { reloaded.shutdown() }
        let restored = try await reloaded.handle(.read(session: id))
        XCTAssertEqual(restored.resetID, archive)
        XCTAssertFalse(restored.items.contains { $0.text == "Keep my history" })
        let restoredArchive = try await reloaded.handle(.read(session: archive))
        XCTAssertEqual(restoredArchive.items.map(\.text), previous.items.map(\.text))
    }

    func testClearRefusesBusyOrStaleConversationWithoutDiscardingMessages() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        let initial = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        let working = try await sessions.handle(.send(session: id, text: "Working", model: nil))
        for revision in [initial.revision, working.revision] {
            do { _ = try await sessions.handle(.clear(session: id, archive: SessionId(), expectedRevision: revision)); XCTFail("Must refuse") }
            catch { }
        }
        let kept = try await sessions.handle(.read(session: id))
        XCTAssertEqual(kept.items.map(\.text), working.items.map(\.text))
        XCTAssertEqual(kept.status, .working)
    }

    func testProviderCommandValidationDoesNotCreateATurnOrQueueEntry() async throws {
        let root = try root()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        for text in ["/review main", "/compact custom instructions", "/clear name", "/unknown arguments"] {
            do {
                _ = try await sessions.handle(.submit(session: id, prompt: AgentPrompt(text: text, model: nil, effort: nil, provider: .codex, planMode: false)))
                XCTFail("Invalid command accepted: \(text)")
            } catch { }
        }
        let snapshot = try await sessions.handle(.read(session: id))
        XCTAssertTrue(snapshot.items.isEmpty)
        XCTAssertTrue(snapshot.queuedPrompts?.isEmpty ?? true)
    }
}

private final class SkillCaptureRuntime: AgentSessionRuntime, @unchecked Sendable {
    private let lock = NSLock()
    let callback: @Sendable (AgentRuntimeEvent) -> Void
    let onSend: @Sendable () throws -> Void
    private var received: [(String, [StagedAgentAttachment])] = []
    var sends: [(String, [StagedAgentAttachment])] { lock.withLock { received } }
    init(_ callback: @escaping @Sendable (AgentRuntimeEvent) -> Void, onSend: @escaping @Sendable () throws -> Void = {}) {
        self.callback = callback; self.onSend = onSend
    }
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {}
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?, attachments: [StagedAgentAttachment]) async throws {
        lock.withLock { received.append((text, attachments)) }
        try onSend()
        callback(.status(.idle))
    }
    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func interrupt() async throws {}
    func stop() {}
}

extension AgentSessionsTests {
    func testNativeClaudeSkillUsesProviderCommandWithoutInstructionMarker() async throws {
        let root = try root()
        let capture = SkillCaptureRuntime { _ in }
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, _ in capture })
        defer { sessions.shutdown() }
        sessions.composerCatalog = { _ in
            var catalog = AgentComposerContextReply(skills: [])
            catalog.commands = [.init(name: "review", description: "Review", isSkill: true, aliases: ["plugin:review"])]
            return catalog
        }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        let prompt = AgentPrompt(text: "/skill:plugin:review check this change", model: nil, effort: nil, provider: .claude, planMode: false)
        _ = try await sessions.handle(.submit(session: id, prompt: prompt))
        _ = try await waitForQueue(sessions, id) { $0.queuedPrompts?.isEmpty == true }
        let delivery = try XCTUnwrap(capture.sends.first)
        XCTAssertEqual(delivery.0, "/plugin:review check this change")
        XCTAssertTrue(delivery.1.isEmpty)
        let snapshot = try await sessions.handle(.read(session: id))
        XCTAssertEqual(snapshot.items.first(where: { $0.kind == .user })?.text, prompt.text)
        sessions.composerCatalog = { _ in throw AgentRuntimeError("Provider unavailable") }
        _ = try await sessions.handle(.submit(session: id, prompt: prompt))
        XCTAssertEqual(capture.sends.count, 1)
    }

    func testTypedSkillResolvesBeforeAcceptanceAndRetriesDoNotRepeatIt() async throws {
        let root = try root()
        let capture = SkillCaptureRuntime { _ in }
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, _ in capture })
        defer { sessions.shutdown() }
        sessions.composerCatalog = { _ in .init(skills: [.init(id: "review", name: "review", description: "Review", path: ServerPath("/skills/review/SKILL.md"), instructions: "Check concurrency.")]) }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        let prompt = AgentPrompt(text: "/skill:review check this change", model: nil, effort: nil, provider: .codex, planMode: false)
        _ = try await sessions.handle(.submit(session: id, prompt: prompt))
        _ = try await waitForQueue(sessions, id) { $0.queuedPrompts?.isEmpty == true }
        let delivery = try XCTUnwrap(capture.sends.first)
        XCTAssertFalse(delivery.0.hasPrefix("/skill:"))
        XCTAssertTrue(delivery.0.contains("check this change"))
        let instructions = try XCTUnwrap(delivery.1.first?.attachment)
        XCTAssertTrue(String(decoding: instructions.data, as: UTF8.self).contains("Check concurrency."))
        sessions.composerCatalog = { _ in throw AgentRuntimeError("Skill removed") }
        _ = try await sessions.handle(.submit(session: id, prompt: prompt))
        XCTAssertEqual(capture.sends.count, 1, "An accepted skill retry must not rediscover or redeliver")
    }

    func testFailedClearArchiveKeepsOriginalTranscriptAndContext() async throws {
        let root = try root()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path })
        defer { sessions.shutdown() }
        let id = SessionId(), archive = SessionId()
        let original = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        try FileManager.default.createDirectory(at: root.appendingPathComponent(archive.description + ".json"), withIntermediateDirectories: true)
        do { _ = try await sessions.handle(.clear(session: id, archive: archive, expectedRevision: original.revision)); XCTFail("Must fail saving archive") }
        catch { }
        let retained = try await sessions.handle(.read(session: id))
        XCTAssertEqual(retained, original)
    }
}

extension AgentSessionsTests {
    func testSkillDiscoveryInFlightCannotSendIntoClearedContext() async throws {
        let root = try root(), gate = AgentSubmissionGate()
        let started = expectation(description: "Discovery started")
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            XCTFail("An old prepared prompt must not start a new context")
            return FakeAgentRuntime(callback)
        })
        defer { sessions.shutdown() }
        sessions.composerCatalog = { _ in
            started.fulfill()
            await gate.wait()
            return .init(skills: [.init(id: "review", name: "review", description: "", path: ServerPath("/skills/review/SKILL.md"), instructions: "Review code")])
        }
        let id = SessionId()
        let initial = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        let delivery = Task {
            try await sessions.handle(.submit(session: id, prompt: AgentPrompt(text: "/skill:review old context", model: nil, effort: nil, provider: .codex, planMode: false)))
        }
        await fulfillment(of: [started], timeout: 5)
        _ = try await sessions.handle(.clear(session: id, archive: SessionId(), expectedRevision: initial.revision))
        await gate.release()
        do { _ = try await delivery.value; XCTFail("Must reject stale prepared message") } catch { }
        let cleared = try await sessions.handle(.read(session: id))
        XCTAssertTrue(cleared.items.isEmpty)
    }
}

/// A server clock tests move forward by days.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_900_000_000)
    var now: Date { lock.withLock { current } }
    func advance(days: Double) { lock.withLock { current = current.addingTimeInterval(days * 86_400) } }
}

/// L1: closing keeps a reopenable conversation; only an explicit retention or delete removes it.
extension AgentSessionsTests {
    func testClosedConversationOutlivesThirtyDaysAndReopensWithItsResourcesAfterRestart() async throws {
        let storage = try root(), repo = try GitTestRepo(commit: false), clock = TestClock()
        try repo.write("file.txt", "before\n")
        try repo.commit("initial")
        let directory = repo.path
        let output = String(repeating: "Tool output\n", count: 3000)
        let factory: AgentSessions.Factory = { _, _, _, callback in
            SkillCaptureRuntime(callback) {
                try "after\n".write(toFile: directory + "/file.txt", atomically: true, encoding: .utf8)
                callback(.providerSession("claude-session"))
                callback(.item(.init(id: "read", kind: .tool, text: "Read", tool: .init(name: "Read", category: .read, output: output, status: .completed))))
            }
        }
        let repository = RepositoryId(), id = SessionId()
        let sessions = try AgentSessions(root: storage, repositoryDirectory: { _ in directory }, clock: { clock.now }, factory: factory)
        _ = try await sessions.handle(.create(session: id, repository: repository, provider: .claude))
        let attachment = AgentChatAttachment(id: "notes", name: "notes.txt", mimeType: "text/plain", data: Data("Notes".utf8))
        _ = try await sessions.handle(.send(session: id, text: "Change this file", model: nil, attachments: [attachment]))
        let finished = try await waitForQueue(sessions, id) { $0.status == .idle && $0.turns?.first?.checkpoint != nil }
        let checkpoint = try XCTUnwrap(finished.turns?.first?.checkpoint)
        let user = try XCTUnwrap(finished.items.first { $0.kind == .user })
        let closed = try await sessions.handle(.close(session: id))
        XCTAssertEqual(closed.status, .closed)
        sessions.shutdown()

        clock.advance(days: 45)
        let restarted = try AgentSessions(root: storage, repositoryDirectory: { _ in directory }, clock: { clock.now }, factory: factory)
        defer { restarted.shutdown() }
        let listed = restarted.savedConversations(repository: repository)
        XCTAssertEqual(listed.map(\.session), [id], "Closed conversations stay listed however old")
        XCTAssertEqual(listed.first { $0.session == id }?.title, "Change this file")
        XCTAssertNil(listed.first { $0.session == id }?.expiresAt)
        guard case .conversation(let reopened) = try await restarted.conversation(.reopen(session: id)) else { return XCTFail("No conversation") }
        XCTAssertEqual(reopened.session, id)
        XCTAssertEqual(reopened.status, .idle)
        XCTAssertEqual(reopened.turns?.first?.checkpoint?.id, checkpoint.id)
        guard case .conversation(let again) = try await restarted.conversation(.reopen(session: id)) else { return XCTFail("No conversation") }
        XCTAssertEqual(again.revision, reopened.revision, "Reopening is idempotent")
        let file = try await restarted.attachment(.init(session: id, item: user.id, attachment: attachment.id))
        XCTAssertEqual(file.attachment.data, attachment.data)
        guard case .toolOutput(let saved) = try await restarted.conversation(.toolOutput(session: id, item: "read")) else { return XCTFail("Missing output") }
        XCTAssertEqual(saved.text, output, "Closing no longer discards whole tool outputs")
        let diff = try await restarted.checkpoint(.init(session: id, checkpoint: checkpoint.id, path: "file.txt"))
        XCTAssertTrue(diff.diff?.rows.contains { $0.text == "+after" } == true)
        XCTAssertFalse(restarted.savedConversations(repository: repository).contains { $0.session == id })
        let next = try await restarted.handle(.send(session: id, text: "Carry on", model: nil))
        XCTAssertEqual(next.items.filter { $0.kind == .user }.map(\.text), ["Change this file", "Carry on"])
    }

    func testCloseKeepsUncertainDeliveryForReviewAndReopenNeverResendsIt() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let factory: AgentSessions.Factory = { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = { try await Task.sleep(for: .seconds(30)) }
            box.install(runtime); return runtime
        }
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        let id = SessionId(), repository = RepositoryId()
        _ = try await sessions.handle(.create(session: id, repository: repository, provider: .claude))
        let prompt = AgentPrompt(text: "Maybe delivered", model: nil, effort: nil, provider: .claude, planMode: false)
        _ = try await sessions.handle(.submit(session: id, prompt: prompt))
        _ = try await waitForQueue(sessions, id) { $0.queuedPrompts?.first?.state == .delivering }
        _ = try await sessions.handle(.close(session: id))
        let closed = try await waitForQueue(sessions, id) { $0.queuedPrompts?.first?.state == .uncertain }
        XCTAssertEqual(closed.queuePaused, true)
        sessions.shutdown()
        let restarted = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        defer { restarted.shutdown() }
        XCTAssertEqual(restarted.savedConversations(repository: repository).first?.needsReview, true)
        guard case .conversation(let reopened) = try await restarted.conversation(.reopen(session: id)) else { return XCTFail("No conversation") }
        XCTAssertEqual(reopened.queuedPrompts?.map(\.id), [prompt.id])
        XCTAssertEqual(reopened.queuedPrompts?.first?.state, .uncertain)
        XCTAssertEqual(reopened.queuePaused, true)
        _ = try await restarted.handle(.submit(session: id, prompt: prompt))
        try await Task.sleep(for: .milliseconds(100))
        let after = try await restarted.handle(.read(session: id))
        XCTAssertEqual(after.items.filter { $0.text == "Maybe delivered" }.count, 1, "The ledger still refuses a second delivery")
    }

    func testRetentionChoiceDeletesAfterItsDaysAndDeleteSparesCheckpointsSharedWithAnArchive() async throws {
        let storage = try root(), repo = try GitTestRepo(commit: false), clock = TestClock()
        try repo.write("file.txt", "before\n")
        try repo.commit("initial")
        let directory = repo.path
        let factory: AgentSessions.Factory = { _, _, _, callback in
            SkillCaptureRuntime(callback) { try "after\n".write(toFile: directory + "/file.txt", atomically: true, encoding: .utf8) }
        }
        let repository = RepositoryId(), id = SessionId(), archive = SessionId(), other = SessionId(), expiring = SessionId()
        var sessions = try AgentSessions(root: storage, repositoryDirectory: { _ in directory }, clock: { clock.now }, factory: factory)
        let cleaned = AgentRuntimeResumes()
        sessions.registerDeletionCleanup { cleaned.append($0.session.description) }
        _ = try await sessions.handle(.create(session: id, repository: repository, provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "Change this file", model: nil))
        let finished = try await waitForQueue(sessions, id) { $0.status == .idle && $0.turns?.first?.checkpoint != nil }
        let checkpoint = try XCTUnwrap(finished.turns?.first?.checkpoint)
        _ = try await sessions.handle(.clear(session: id, archive: archive, expectedRevision: finished.revision))
        let archived = storage.appendingPathComponent("checkpoints/\(archive)/\(checkpoint.id).json")
        let record = try JSONDecoder().decode(AgentCheckpointRecord.self, from: Data(contentsOf: archived))
        // Another closed conversation whose checkpoint names the archive's snapshots.
        _ = try await sessions.handle(.create(session: other, repository: repository, provider: .claude))
        _ = try await sessions.handle(.close(session: other))
        try FileManager.default.createDirectory(at: storage.appendingPathComponent("checkpoints/\(other)"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: archived, to: storage.appendingPathComponent("checkpoints/\(other)/\(checkpoint.id).json"))
        do {
            _ = try await sessions.conversation(.delete(session: id))
            XCTFail("An open conversation can't be deleted")
        } catch {}
        guard case .deleted(let deletion) = try await sessions.conversation(.delete(session: other)) else { return XCTFail("Not deleted") }
        XCTAssertEqual(deletion.removedCheckpoints, 0)
        XCTAssertEqual(deletion.sharedCheckpoints, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.appendingPathComponent("\(other).json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.appendingPathComponent("checkpoints/\(other)").path))
        XCTAssertEqual(try GitTestRepo.git(directory, "rev-parse", record.before.reference).trimmingCharacters(in: .whitespacesAndNewlines), record.before.tree)
        let diff = try await sessions.checkpoint(.init(session: archive, checkpoint: checkpoint.id, path: "file.txt"))
        XCTAssertTrue(diff.diff?.rows.contains { $0.text == "+after" } == true, "The archive keeps its checkpoint")
        let kept = try await sessions.handle(.read(session: id))
        XCTAssertEqual(kept.session, id, "Only the selected conversation goes")

        // An explicit retention deletes once its days pass, across restarts.
        _ = try await sessions.handle(.create(session: expiring, repository: repository, provider: .claude))
        guard case .conversation = try await sessions.conversation(.setRetention(session: expiring, retention: .init(deleteAfterDays: 30))) else { return XCTFail() }
        _ = try await sessions.handle(.close(session: expiring))
        XCTAssertNotNil(sessions.savedConversations(repository: repository).first { $0.session == expiring }?.expiresAt)
        sessions.shutdown()
        clock.advance(days: 29)
        sessions = try AgentSessions(root: storage, repositoryDirectory: { _ in directory }, clock: { clock.now }, factory: factory)
        _ = try await sessions.handle(.read(session: expiring))
        _ = try await sessions.handle(.read(session: archive))
        sessions.shutdown()
        clock.advance(days: 2)
        sessions = try AgentSessions(root: storage, repositoryDirectory: { _ in directory }, clock: { clock.now }, factory: factory)
        sessions.shutdown()
        do {
            _ = try await sessions.handle(.read(session: expiring))
            XCTFail("Its retention ran out")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.appendingPathComponent("\(expiring).json").path))
        sessions = try AgentSessions(root: storage, repositoryDirectory: { _ in directory }, clock: { clock.now }, factory: factory)
        defer { sessions.shutdown() }
        _ = try await sessions.handle(.read(session: archive))
        guard case .deleted(let last) = try await sessions.conversation(.delete(session: archive)) else { return XCTFail("Not deleted") }
        XCTAssertEqual(last.removedCheckpoints, 2, "Once nothing else uses them, the snapshots go too")
        XCTAssertThrowsError(try GitTestRepo.git(directory, "rev-parse", "--verify", record.before.reference))
        XCTAssertEqual(cleaned.values, [other.description], "Registered cleanups ran for the deletion they saw")
    }
}

/// L3 and L4 through the sessions store.
extension AgentSessionsTests {
    func testDecisionMustBeOneTheRequestOfferedAndIsRecordedOnce() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback); box.install(runtime); return runtime
        })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .codex))
        _ = try await sessions.handle(.send(session: id, text: "Go", model: nil))
        let offered = AgentApprovalRequest(kind: "command", decisions: [
            .init(id: "acceptForSession", kind: .allowForSession, title: "Allow for this session"),
            .init(id: "decline", kind: .decline, title: "Decline"),
        ])
        box.runtime?.callback(.item(AgentChatItem(id: "r1", kind: .approval, text: "make", isComplete: false, approval: offered)))
        box.runtime?.callback(.status(.waiting))
        _ = try await waitForQueue(sessions, id) { $0.status == .waiting }
        do {
            _ = try await sessions.handle(.decide(session: id, request: "r1", decision: "accept"))
            XCTFail("Only offered decisions are sent")
        } catch {}
        let decided = try await sessions.handle(.decide(session: id, request: "r1", decision: "decline"))
        XCTAssertEqual(decided.items.first { $0.id == "r1" }?.isComplete, true)
        XCTAssertEqual(box.runtime?.decisions, ["r1:decline"])
        do {
            _ = try await sessions.handle(.decide(session: id, request: "r1", decision: "acceptForSession"))
            XCTFail("A settled request takes no other decision")
        } catch {}
        XCTAssertEqual(box.runtime?.decisions, ["r1:decline"])
    }

    func testUsageLimitStopKeepsItsResetAndRetriesAreDeliveredTheIntendedNumberOfTimes() async throws {
        let root = try root(), sent = AgentRuntimeResumes()
        let reset = Date(timeIntervalSince1970: 1_950_000_000)
        let factory: AgentSessions.Factory = { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                sent.append("send")
                if sent.values.count == 1 {
                    callback(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: reset, message: "Usage limit reached")))
                    callback(.failure("You've hit your usage limit."))
                } else {
                    callback(.status(.idle))
                }
            }
            return runtime
        }
        let id = SessionId()
        var sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "Long task", model: nil))
        let failed = try await waitForQueue(sessions, id) { $0.status == .failed }
        XCTAssertEqual(failed.turns?.last?.rateLimit, AgentRateLimitStop(resetsAt: reset, message: "Usage limit reached"))
        XCTAssertEqual(failed.turns?.last?.outcome, .failed)
        sessions.shutdown()
        sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        let reconnected = try await sessions.handle(.read(session: id))
        XCTAssertEqual(reconnected.turns?.last?.rateLimit?.resetsAt, reset, "The reset survives reconnects and restarts")

        // A cancelled schedule delivers nothing.
        let later = AgentPrompt(text: "Long task", model: nil, effort: nil, provider: .claude, planMode: false)
        let scheduled = try await sessions.handle(.schedule(session: id, prompt: later, at: Date().addingTimeInterval(3600)))
        XCTAssertEqual(scheduled.queuedPrompts?.first?.scheduledAt.map { $0 > Date() }, true)
        XCTAssertEqual(scheduled.queuePaused, false)
        sessions.shutdown()
        sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        let restored = try await sessions.handle(.read(session: id))
        XCTAssertEqual(restored.queuedPrompts?.first?.id, later.id, "The schedule is kept on the server")
        XCTAssertEqual(restored.queuePaused, false)
        let revision = try XCTUnwrap(restored.queuedPrompts?.first?.revision)
        _ = try await sessions.handle(.removeQueued(session: id, id: later.id, expectedRevision: revision))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sent.values.count, 1)

        // A scheduled retry racing a reconnect that sends the schedule again runs once.
        let soon = AgentPrompt(text: "Long task", model: nil, effort: nil, provider: .claude, planMode: false)
        _ = try await sessions.handle(.schedule(session: id, prompt: soon, at: Date().addingTimeInterval(0.3)))
        _ = try await sessions.handle(.schedule(session: id, prompt: soon, at: Date().addingTimeInterval(0.3)))
        _ = try await waitForQueue(sessions, id) { $0.status == .idle && ($0.queuedPrompts ?? []).isEmpty }
        _ = try await sessions.handle(.schedule(session: id, prompt: soon, at: Date()))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sent.values.count, 2)

        // A manual retry, resent after a dropped reply, also runs once.
        let manual = AgentPrompt(text: "Long task", model: nil, effort: nil, provider: .claude, planMode: false)
        _ = try await sessions.handle(.submit(session: id, prompt: manual))
        _ = try await sessions.handle(.submit(session: id, prompt: manual))
        _ = try await waitForQueue(sessions, id) { $0.status == .idle && ($0.queuedPrompts ?? []).isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sent.values.count, 3)
        sessions.shutdown()
    }

    func testAUsageLimitStopContinuesByItselfAtTheResetAndStopsLoopingWithoutProgress() async throws {
        let root = try root(), box = AgentRuntimeBox()
        let factory: AgentSessions.Factory = { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = {
                // Every turn hits the limit, resetting just ahead, without the agent replying.
                callback(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: Date().addingTimeInterval(0.4),
                                                     message: "Usage limit reached")))
                callback(.failure("You've hit your usage limit."))
            }
            box.install(runtime)
            return runtime
        }
        let id = SessionId()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: factory)
        defer { sessions.shutdown() }
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "Long task", model: nil))
        let stop = try await waitForQueue(sessions, id) { $0.status == .failed && $0.turns?.last?.rateLimit != nil }
        XCTAssertNil(stop.queuedPrompts?.first, "Nothing resumes until the user turns auto-resume on")

        // Turning it on and off again withdraws the resume it scheduled.
        let on = try await sessions.handle(.setAutoResume(session: id, enabled: true))
        XCTAssertEqual(on.autoResume, true)
        XCTAssertEqual(on.queuedPrompts?.first?.text, AgentUsageResume.prompt, "The pane shows it as a scheduled retry")
        XCTAssertEqual(on.queuePaused, false)
        let off = try await sessions.handle(.setAutoResume(session: id, enabled: false))
        XCTAssertNil(off.autoResume)
        XCTAssertNil(off.queuedPrompts?.first)

        _ = try await sessions.handle(.setAutoResume(session: id, enabled: true))

        // It continues at each reset, then waits for the user once resuming makes no progress.
        let resumes = AgentUsageResume.maxAttempts
        let stopped = try await waitForQueue(sessions, id) {
            $0.status == .failed && $0.items.filter { $0.kind == .user }.count == 1 + resumes
        }
        try await Task.sleep(for: .milliseconds(400))
        let settled = try await sessions.handle(.read(session: id))
        XCTAssertEqual(settled.items.filter { $0.kind == .user }.count, 1 + resumes)
        XCTAssertNil(settled.queuedPrompts?.first, "No further resume is scheduled")
        XCTAssertNotNil(stopped.turns?.last?.rateLimit)
        XCTAssertEqual(box.runtime?.texts.last, AgentUsageResume.prompt)
    }
}

/// Holds each turn in `setPlan`, before its attachments are written, until released.
private final class HeldStagingRuntime: AgentSessionRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private var isReleased = false
    let callback: @Sendable (AgentRuntimeEvent) -> Void
    init(_ callback: @escaping @Sendable (AgentRuntimeEvent) -> Void) { self.callback = callback }
    func release() { lock.withLock { isReleased = true } }
    func setPlan(_ enabled: Bool) async throws {
        while !lock.withLock({ isReleased }) { try await Task.sleep(for: .milliseconds(10)) }
    }
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws { callback(.status(.idle)) }
    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func interrupt() async throws {}
    func stop() {}
}

extension AgentSessionsTests {
    func testSentAttachmentPreviewsBeforeItIsWrittenToDisk() async throws {
        let root = try root()
        let runtime = HeldStagingRuntime { _ in }
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, _ in runtime })
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        let png = AgentChatAttachment(name: "Screenshot.png", mimeType: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]))
        let send = Task { try await sessions.handle(.send(session: id, text: "Look", model: nil, attachments: [png])) }
        let user = try await waitForUserItem(sessions, id)
        // The message is on screen while its turn still waits to write the file.
        let early = try await sessions.attachment(.init(session: id, item: user.id, attachment: png.id))
        XCTAssertEqual(early.attachment.data, png.data)
        runtime.release()
        _ = try await send.value
        let stored = try await sessions.attachment(.init(session: id, item: user.id, attachment: png.id))
        XCTAssertEqual(stored.attachment.data, png.data)
    }

    private func waitForUserItem(_ sessions: AgentSessions, _ id: SessionId) async throws -> AgentChatItem {
        for _ in 0..<300 {
            if let user = try? await sessions.handle(.read(session: id)).items.first(where: { $0.kind == .user }) { return user }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AgentRuntimeError("The message never appeared.")
    }
}

extension AgentSessionsTests {
    func testAConversationKeepsTheProviderItChoseAndStartsWithItsSettings() async throws {
        let root = try root()
        let box = AgentRuntimeBox()
        let settings = AgentProviderSettings(providers: [
            .builtIn(.claude),
            AgentProviderConfig(id: "claude-2", kind: .claude, arguments: ["--chrome"]),
            AgentProviderConfig(id: "off", kind: .claude, enabled: false),
        ])
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = { callback(.status(.idle)) }
            box.install(runtime)
            return runtime
        })
        sessions.providers = { id, kind in settings.provider(id, kind: kind) }
        defer { sessions.shutdown() }

        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, repository: RepositoryId(), provider: .claude))
        let started = try await sessions.handle(.send(session: id, text: "Start", model: nil, provider: .claude, providerID: "claude-2"))
        XCTAssertEqual(started.providerID, "claude-2")
        XCTAssertEqual(box.runtime?.launches.last?.provider?.arguments, ["--chrome"])

        // A prompt without a provider ID, as from an older app, carries on with the same provider.
        let next = try await sessions.handle(.send(session: id, text: "Next", model: nil, provider: .claude))
        XCTAssertEqual(next.providerID, "claude-2")
        // Another account takes the conversation over from its transcript, with its own settings.
        let moved = try await sessions.handle(.send(session: id, text: "Other account", model: nil, provider: .claude, providerID: "claude"))
        XCTAssertNil(moved.providerID)
        XCTAssertEqual(box.runtime?.launches.last?.provider?.arguments, [])
        XCTAssertTrue(box.runtime?.texts.last?.contains("[User]\nNext") == true)
        do {
            _ = try await sessions.handle(.send(session: id, text: "Off", model: nil, provider: .claude, providerID: "off"))
            XCTFail("A provider turned off takes over no conversation")
        } catch {
            XCTAssertTrue("\(error)".contains("turned off"), "\(error)")
        }

        let fresh = SessionId()
        _ = try await sessions.handle(.create(session: fresh, repository: RepositoryId(), provider: .claude))
        do {
            _ = try await sessions.handle(.send(session: fresh, text: "Hi", model: nil, provider: .claude, providerID: "off"))
            XCTFail("A provider turned off starts no conversation")
        } catch {
            XCTAssertTrue("\(error)".contains("turned off"), "\(error)")
        }
    }

    func testLiveViewerOverridesStaleInfrastructureEmitsSeatSwitchDeltasAndInheritsToChildren() async throws {
        let root = try root()
        let box = AgentRuntimeBox()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path }, factory: { _, _, _, callback in
            let runtime = FakeAgentRuntime(callback)
            runtime.onSend = { callback(.status(.idle)) }
            box.install(runtime)
            return runtime
        })
        defer { sessions.shutdown() }
        // Stale server infrastructure claims the user sits at this Mac locally.
        let staleLocal = Infrastructure(computers: [
            .init(id: "mini", name: "Mac Mini M2 Pro", role: .seat),
            .init(id: "air", name: "MacBook Air", role: .tabServer),
        ], receiver: "mini")
        sessions.infrastructure = { staleLocal }
        sessions.machine = MachineInfo(name: "Mac Mini M2 Pro")

        let parent = SessionId(), repo = RepositoryId()
        _ = try await sessions.handle(.create(session: parent, repository: repo, provider: .claude),
                                      viewer: .remoteMac(name: "Hugo’s MacBook Air"))
        // First turn from MacBook Air: launch instructions use the live remote viewer, not staleLocal.
        let first = try await sessions.handle(.send(session: parent, text: "Show the page", model: nil),
                                              viewer: .remoteMac(name: "Hugo’s MacBook Air"))
        let instructions = try XCTUnwrap(box.runtime?.launches.first?.instructions)
        XCTAssertTrue(instructions.contains("Hugo’s MacBook Air"), instructions)
        XCTAssertTrue(instructions.contains("cannot see this Mac's display"), instructions)
        XCTAssertEqual(box.runtime?.texts.last, "Show the page")
        XCTAssertEqual(first.items.last?.text, "Show the page")

        // Second turn from the same MacBook Air: no redundant delta.
        _ = try await sessions.handle(.send(session: parent, text: "Refresh it", model: nil),
                                      viewer: .remoteMac(name: "Hugo’s MacBook Air"))
        XCTAssertEqual(box.runtime?.texts.last, "Refresh it")

        // Third turn from iPhone: compact viewer-switch delta is prepended to the runtime prompt,
        // while the saved user item stays clean.
        let third = try await sessions.handle(.send(session: parent, text: "Check on phone", model: nil),
                                              viewer: .mobile(name: "Hugo’s iPhone"))
        XCTAssertTrue(box.runtime?.texts.last?.contains("Hugo’s iPhone") == true)
        XCTAssertTrue(box.runtime?.texts.last?.hasSuffix("\n\nCheck on phone") == true)
        XCTAssertEqual(third.items.last?.text, "Check on phone")

        // Child agent spawned by the parent inherits the parent's active mobile viewer.
        let child = SessionId()
        _ = try await sessions.handle(.create(session: child, repository: repo, provider: .claude), caller: parent)
        _ = try await sessions.handle(.send(session: child, text: "Do child task", model: nil), caller: parent)
        let childInstructions = try XCTUnwrap(box.runtime?.launches.first?.instructions)
        XCTAssertTrue(childInstructions.contains("Hugo’s iPhone"), childInstructions)
        XCTAssertTrue(childInstructions.contains("0.0.0.0"), childInstructions)
    }
}
