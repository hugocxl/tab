import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

/// A provider that keeps the instructions it was launched with and never answers.
private final class ContextRuntimes: @unchecked Sendable {
    private let lock = NSLock()
    private var launched: [SessionId: String] = [:]

    func instructions(_ agent: SessionId) -> String? { lock.withLock { launched[agent] } }

    func make() -> any AgentSessionRuntime {
        Runtime { [self] launch in
            guard let agent = launch.environment["TAB_AGENT_ID"].flatMap(SessionId.init(string:)) else { return }
            lock.withLock { launched[agent] = launch.instructions }
        }
    }

    private struct Runtime: AgentSessionRuntime {
        let prepared: @Sendable (AgentLaunch) -> Void
        func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {}
        func approve(request: String, allow: Bool) async throws {}
        func setAccess(_ mode: AgentAccessMode) async throws {}
        func interrupt() async throws {}
        func stop() {}
        func prepare(_ launch: AgentLaunch) { prepared(launch) }
    }
}

/// Test runtime that records every sent prompt and exposes its event emitter by session ID.
private final class FanInRuntime: AgentSessionRuntime, @unchecked Sendable {
    private let sent: LockedBox<[(SessionId, String)]>
    private let emitters: LockedBox<[SessionId: @Sendable (AgentRuntimeEvent) -> Void]>
    private let emit: @Sendable (AgentRuntimeEvent) -> Void
    private var session: SessionId?

    init(sent: LockedBox<[(SessionId, String)]>,
         emitters: LockedBox<[SessionId: @Sendable (AgentRuntimeEvent) -> Void]>,
         emit: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.sent = sent
        self.emitters = emitters
        self.emit = emit
    }

    func prepare(_ launch: AgentLaunch) {
        guard let id = launch.environment["TAB_AGENT_ID"].flatMap(SessionId.init(string:)) else { return }
        session = id
        var map = emitters.get()
        map[id] = emit
        emitters.set(map)
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        if let session { sent.set(sent.get() + [(session, text)]) }
    }

    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func interrupt() async throws {}
    func stop() {}
}

/// Test runtime that records provider + sent prompt and exposes its event emitter for rate-limit failover tests.
private final class FailoverRuntime: AgentSessionRuntime, @unchecked Sendable {
    private let provider: AgentChatProvider
    private let sent: LockedBox<[(SessionId, AgentChatProvider, String)]>
    private let emitters: LockedBox<[SessionId: @Sendable (AgentRuntimeEvent) -> Void]>
    private let emit: @Sendable (AgentRuntimeEvent) -> Void
    private var session: SessionId?

    init(provider: AgentChatProvider,
         sent: LockedBox<[(SessionId, AgentChatProvider, String)]>,
         emitters: LockedBox<[SessionId: @Sendable (AgentRuntimeEvent) -> Void]>,
         emit: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.sent = sent
        self.emitters = emitters
        self.emit = emit
    }

    func prepare(_ launch: AgentLaunch) {
        guard let id = launch.environment["TAB_AGENT_ID"].flatMap(SessionId.init(string:)) else { return }
        session = id
        var map = emitters.get()
        map[id] = emit
        emitters.set(map)
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        if let session { sent.set(sent.get() + [(session, provider, text)]) }
    }

    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func interrupt() async throws {}
    func stop() {}
}

final class ProjectTests: XCTestCase {
    // MARK: Store

    func testTheStoreKeepsSettingsInstructionsAndMemoryOnDisk() throws {
        let store = try makeStore()
        let revisions = LockedBox<[UInt64]>([])
        store.onChange = { revision in revisions.set(revisions.get() + [revision]) }
        let id = RepositoryId()
        let folder = try store.create(ProjectConfig(project: id, name: "Launch", description: "Ship it",
                                                    instructions: "Be brief."))
        for name in ["project.json", "INSTRUCTIONS.md", "MEMORY.md", "memory", "files"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path), name)
        }
        XCTAssertEqual(store.projects(), [id])
        XCTAssertEqual(try store.config(id).instructions, "Be brief.")

        // Agents change files on disk; the next snapshot shows them.
        try Data("Edited by an agent.".utf8).write(to: folder.appendingPathComponent("INSTRUCTIONS.md"))
        try Data("Decided: weekly releases.".utf8).write(to: folder.appendingPathComponent("MEMORY.md"))
        try Data("notes".utf8).write(to: folder.appendingPathComponent("memory/decisions.md"))
        try Data("spec".utf8).write(to: folder.appendingPathComponent("files/spec.txt"))
        try Data("hidden".utf8).write(to: folder.appendingPathComponent("files/.DS_Store"))
        let snapshot = try store.snapshot(id)
        XCTAssertEqual(snapshot.config.instructions, "Edited by an agent.")
        XCTAssertEqual(snapshot.memory, "Decided: weekly releases.")
        XCTAssertEqual(snapshot.memoryFiles.map(\.name), ["decisions.md"])
        XCTAssertEqual(snapshot.contextFiles.map(\.name), ["spec.txt"], "hidden files are left out")
        XCTAssertEqual(snapshot.contextFiles.first?.size, 4)
        XCTAssertGreaterThan(snapshot.totalBytes, 0)

        let updated = try store.update(id) { $0.name = "Launch v2" }
        XCTAssertEqual(updated.name, "Launch v2")
        XCTAssertNotNil(updated.updatedAt)
        XCTAssertEqual(try store.config(id).name, "Launch v2")
        XCTAssertEqual(revisions.get().count, 2)
        XCTAssertEqual(revisions.get(), revisions.get().sorted(), "revisions only grow")

        try store.remove(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(store.projects(), [])
        XCTAssertThrowsError(try store.snapshot(id))
    }

    func testMemoryAndContextFilesAreWrittenReadAndDeleted() throws {
        let store = try makeStore()
        let id = RepositoryId()
        try store.create(ProjectConfig(project: id, name: "Docs"))
        try store.writeMemory(id, name: ProjectFile.mainMemory, content: "Main memory")
        try store.writeMemory(id, name: "people.md", content: "Ana owns design")
        try store.addContextFile(id, name: "brief.pdf", data: Data([1, 2, 3]))
        XCTAssertEqual(try store.read(id, kind: .memory, name: "MEMORY.md"), Data("Main memory".utf8))
        XCTAssertEqual(try store.read(id, kind: .memory, name: "people.md"), Data("Ana owns design".utf8))
        XCTAssertEqual(try store.read(id, kind: .contextFile, name: "brief.pdf"), Data([1, 2, 3]))

        let upload = store.root.appendingPathComponent("upload.bin")
        try Data([9]).write(to: upload)
        try store.importContextFile(id, from: upload, name: "brief.pdf")
        XCTAssertEqual(try store.read(id, kind: .contextFile, name: "brief.pdf"), Data([9]), "an import replaces the file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: upload.path), "the upload is moved, not copied")

        try store.delete(id, kind: .memory, name: "MEMORY.md")
        try store.delete(id, kind: .memory, name: "people.md")
        try store.delete(id, kind: .contextFile, name: "brief.pdf")
        let snapshot = try store.snapshot(id)
        XCTAssertEqual(snapshot.memory, "", "deleting MEMORY.md empties it")
        XCTAssertEqual(snapshot.memoryFiles, [])
        XCTAssertEqual(snapshot.contextFiles, [])
        XCTAssertThrowsError(try store.delete(id, kind: .contextFile, name: "brief.pdf"))
    }

    func testFileNamesCantReachOutsideTheProject() throws {
        let store = try makeStore()
        let id = RepositoryId()
        let folder = try store.create(ProjectConfig(project: id, name: "Safe"))
        let secret = store.root.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)
        for name in ["../secret.txt", "../../secret.txt", "a/b", "a\\b", "..", ".", "", ".hidden", "x\u{0}y", "tab\tname",
                     String(repeating: "a", count: 256)] {
            XCTAssertThrowsError(try store.read(id, kind: .contextFile, name: name), name)
            XCTAssertThrowsError(try store.writeMemory(id, name: name, content: "x"), name)
            XCTAssertThrowsError(try store.addContextFile(id, name: name, data: Data()), name)
            XCTAssertThrowsError(try store.delete(id, kind: .memory, name: name), name)
        }
        // A link an agent left in files/ is never followed.
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("files/link.txt"), withDestinationURL: secret)
        XCTAssertThrowsError(try store.read(id, kind: .contextFile, name: "link.txt"))
        XCTAssertThrowsError(try store.addContextFile(id, name: "link.txt", data: Data("overwrite".utf8)))
        XCTAssertEqual(try String(contentsOf: secret, encoding: .utf8), "secret")
        XCTAssertEqual(try store.snapshot(id).contextFiles, [], "links aren't listed")
    }

    // MARK: Agent instructions

    func testACoordinatorIsToldToDelegateAndAThreadToReport() {
        let shared = AgentContext.Repository.ProjectInfo(isCoordinator: true, description: "Launch the beta",
                                                         instructions: "Write plainly.", memory: "Beta date: March",
                                                         memoryFiles: ["risks.md"], contextFiles: ["spec.pdf"])
        let coordinator = AgentContext(place: .agentPane(agent: "a"), repository: AgentContext.Repository(
            name: "Beta", directory: "/p/beta", kind: .project(shared))).text
        XCTAssertTrue(coordinator.contains("coordinator of the project Beta"))
        XCTAssertTrue(coordinator.contains("tab thread new"))
        XCTAssertTrue(coordinator.contains("tab agent providers"))
        XCTAssertTrue(coordinator.contains("--profile fast|balanced|deep|review"))
        XCTAssertTrue(coordinator.contains("--group"))
        XCTAssertTrue(coordinator.contains("tab agent list --children"))
        XCTAssertTrue(coordinator.contains("MEMORY.md"))
        XCTAssertFalse(coordinator.contains("tab pane new terminal"), "a project has no panes to open")

        var threadInfo = shared
        threadInfo.isCoordinator = false
        let thread = AgentContext(place: .agentPane(agent: "b"), repository: AgentContext.Repository(
            name: "Beta", directory: "/p/beta", kind: .project(threadInfo))).text
        XCTAssertTrue(thread.contains("thread of the project Beta"))
        XCTAssertTrue(thread.contains("tab agent status"))
        XCTAssertFalse(thread.contains("tab thread new"))
        XCTAssertFalse(thread.contains("tab pane new"))

        // Oversized MEMORY.md is bounded inline to keep system prompt safe from ARG_MAX.
        let huge = String(repeating: "a", count: AgentContext.maxInlineMemoryBytes + 4_000)
        let bounded = AgentContext(place: .agentPane(agent: "m"), repository: AgentContext.Repository(
            name: "Beta", directory: "/p/beta", kind: .project(.init(isCoordinator: false, memory: huge)))).text
        XCTAssertTrue(bounded.contains("bytes omitted in middle"))
        XCTAssertLessThan(bounded.utf8.count, huge.utf8.count)
        for text in [coordinator, thread] {
            XCTAssertTrue(text.contains("## Project goal\n\nLaunch the beta"))
            XCTAssertTrue(text.contains("## Project instructions\n\nWrite plainly."))
            XCTAssertTrue(text.contains("Beta date: March"))
            XCTAssertTrue(text.contains("`risks.md`"))
            XCTAssertTrue(text.contains("## Shared context files"))
            XCTAssertTrue(text.contains("`spec.pdf`"))
        }

        let empty = AgentContext(place: .agentPane(agent: "c"), repository: AgentContext.Repository(
            name: "Bare", directory: "/p/bare", kind: .project(.init(isCoordinator: false)))).text
        for section in ["## Project goal", "## Project instructions", "## Project memory", "## Shared context files"] {
            XCTAssertFalse(empty.contains(section), "empty sections are left out")
        }
    }

    func testAThreadStartsUnderItsParentWithItsProviderAndTitle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtimes = ContextRuntimes()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                         factory: { _, _, _, _ in runtimes.make() })
        defer { sessions.shutdown() }
        let project = RepositoryId()
        let coordinator = AgentProjectStart(project: project, provider: .claude)
        sessions.repositoryContext = { id, session in
            AgentContext.Repository(name: "Beta", directory: root.path,
                                    kind: .project(.init(isCoordinator: session == coordinator.session)))
        }
        _ = try await sessions.start(coordinator)
        let thread = try await sessions.start(AgentProjectStart(project: project, provider: .codex, providerID: "work",
                                                                model: "gpt-5", accessMode: .fullAccess,
                                                                parent: coordinator.session, autoResume: true,
                                                                title: "Survey the code"))
        XCTAssertEqual(thread.parent, coordinator.session)
        XCTAssertEqual(thread.providerID, "work")
        XCTAssertEqual(thread.model, "gpt-5")
        XCTAssertEqual(thread.providerTitle, "Survey the code")
        XCTAssertEqual(thread.autoResume, true)
        XCTAssertEqual(Set(sessions.snapshots(project: project).map(\.session)), [coordinator.session, thread.session])

        // Each learns its role when its provider starts.
        _ = try await sessions.handle(.send(session: coordinator.session, text: "Plan", model: nil))
        _ = try await sessions.handle(.send(session: thread.session, text: "Go", model: nil))
        XCTAssertTrue(runtimes.instructions(coordinator.session)?.contains("coordinator of the project Beta") == true)
        XCTAssertTrue(runtimes.instructions(thread.session)?.contains("thread of the project Beta") == true)

        let listed = Server.thread(try await sessions.handle(.read(session: thread.session)))
        XCTAssertEqual(listed.title, "Survey the code")
        XCTAssertEqual(listed.provider, .codex)
        XCTAssertEqual(listed.turnCount, 1)
        XCTAssertNotNil(listed.startedAt)

        // An agent outside the project can't start its threads.
        let outsider = SessionId()
        _ = try await sessions.handle(.create(session: outsider, repository: RepositoryId(), provider: .claude))
        do {
            _ = try await sessions.start(AgentProjectStart(project: project, provider: .claude, caller: outsider))
            XCTFail("an outside agent started a thread")
        } catch let error as ServiceError {
            XCTAssertEqual(error.code, .unauthorized)
        }
    }

    // MARK: Server

    func testTheServerCreatesUpdatesListsAndDeletesProjects() throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        let created = try request(client, .create(ProjectCreate(
            name: " Launch ", description: "Ship the beta", instructions: "Be brief.", coordinatorProvider: .claude,
            coordinatorModel: "opus", coordinatorAutoResetTokens: 200_000)))
        guard case .created(let descriptor, let snapshot) = created else { return XCTFail("\(created)") }
        XCTAssertEqual(descriptor.kind, .project)
        XCTAssertEqual(descriptor.name, "Launch")
        XCTAssertEqual(snapshot.config.name, "Launch")
        XCTAssertEqual(snapshot.config.coordinatorAutoResetTokens, 200_000)
        let coordinator = try XCTUnwrap(snapshot.config.coordinatorSession)
        XCTAssertEqual(server.server.agents.snapshot(coordinator)?.model, "opus")
        XCTAssertEqual(server.server.agents.snapshot(coordinator)?.accessMode, .fullAccess)
        let tabs = server.server.tabs.snapshot().repositories.first { $0.repository == descriptor.id }?.tabs ?? []
        XCTAssertEqual(tabs.count, 1)
        XCTAssertEqual(tabs.first?.panes.first?.content, .agent(session: coordinator, provider: .claude))
        _ = try client.wait("a change event") {
            client.events.first { if case .changed(.projects, _) = $0 { true } else { false } }
        }

        guard case .list(let projects) = try request(client, .list) else { return XCTFail() }
        XCTAssertEqual(projects.map(\.config.project), [descriptor.id])

        let renamed = try request(client, .update(ProjectUpdate(project: descriptor.id, name: "Beta",
                                                                instructions: "Be kind.", clearCoordinatorModel: true,
                                                                coordinatorAutoResetTokens: 300_000)))
        guard case .snapshot(let updated) = renamed else { return XCTFail("\(renamed)") }
        XCTAssertEqual(updated.config.name, "Beta")
        XCTAssertEqual(updated.config.instructions, "Be kind.")
        XCTAssertNil(updated.config.coordinatorModel)
        XCTAssertEqual(updated.config.coordinatorAutoResetTokens, 300_000)
        guard case .snapshot(let cleared) = try request(client, .update(ProjectUpdate(project: descriptor.id,
                                                                                      clearCoordinatorAutoResetTokens: true)))
        else { return XCTFail() }
        XCTAssertNil(cleared.config.coordinatorAutoResetTokens)
        XCTAssertEqual(try server.server.catalog.repository(descriptor.id).name, "Beta", "the catalog is renamed too")

        guard case .snapshot = try request(client, .writeMemory(project: descriptor.id, name: "MEMORY.md", content: "Remember")),
              case .fileContent(_, let data) = try request(client, .readFile(project: descriptor.id, kind: .memory, name: "MEMORY.md"))
        else { return XCTFail() }
        XCTAssertEqual(data, Data("Remember".utf8))
        XCTAssertEqual(try errorCode(client, .readFile(project: descriptor.id, kind: .contextFile, name: "../project.json")), .badPath)
        // A repository isn't a project.
        XCTAssertEqual(try errorCode(client, .read(project: try client.home())), .badRequest)

        let folder = server.server.projectStore.folder(descriptor.id)
        guard case .deleted(let deleted) = try request(client, .delete(project: descriptor.id)) else { return XCTFail() }
        XCTAssertEqual(deleted, descriptor.id)
        XCTAssertThrowsError(try server.server.catalog.repository(descriptor.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(server.server.agents.snapshot(coordinator)?.status, .closed, "its agents stop with it")
        XCTAssertNil(server.server.tabs.snapshot().repositories.first { $0.repository == descriptor.id })
    }

    func testThreadsListUnderTheCoordinatorNewestFirst() async throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        guard case .created(let descriptor, let snapshot) = try request(client, .create(ProjectCreate(name: "Work")))
        else { return XCTFail() }
        let coordinator = try XCTUnwrap(snapshot.config.coordinatorSession)
        let first = try await server.server.agents.start(AgentProjectStart(project: descriptor.id, provider: .claude,
                                                                           parent: coordinator, title: "First"))
        try await Task.sleep(for: .milliseconds(5))
        let second = try await server.server.agents.start(AgentProjectStart(project: descriptor.id, provider: .claude,
                                                                            parent: coordinator, title: "Second"))
        guard case .threads(let threads) = try request(client, .listThreads(project: descriptor.id)) else { return XCTFail() }
        XCTAssertEqual(Set(threads.map(\.id)), [first.session, second.session], "the coordinator isn't a thread")
        XCTAssertEqual(threads.map(\.title).sorted(), ["First", "Second"])
        XCTAssertEqual(server.server.agents.snapshot(first.session)?.parent, coordinator)
        // Threads start only in a project the server has.
        XCTAssertEqual(try errorCode(client, .createThread(ProjectThreadCreate(project: ProjectId(), prompt: "x"))),
                       .unknownRepository)
    }

    func testAnImportTakesOnlyTheServersOwnUploads() throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        guard case .created(let descriptor, _) = try request(client, .create(ProjectCreate(name: "Files")))
        else { return XCTFail() }
        let outside = server.root.appendingPathComponent("outside.txt")
        try Data("x".utf8).write(to: outside)
        XCTAssertEqual(try errorCode(client, .importContextUpload(project: descriptor.id, uploadPath: ServerPath(outside.path),
                                                                  name: "outside.txt")), .badPath)
        let uploads = server.configuration.uploads
        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true)
        let upload = uploads.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: upload)
        guard case .snapshot(let snapshot) = try request(client, .importContextUpload(
            project: descriptor.id, uploadPath: ServerPath(upload.path), name: "notes.txt")) else { return XCTFail() }
        XCTAssertEqual(snapshot.contextFiles.map(\.name), ["notes.txt"])
    }

    // MARK: Orchestration, Coordination & Failover

    func testProjectAllowsMoreThanSixteenHistoricalThreadsWhileCappingActiveConcurrency() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-cap-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtimes = ContextRuntimes()
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                         factory: { _, _, _, _ in runtimes.make() })
        defer { sessions.shutdown() }
        let project = RepositoryId()
        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude))

        // Start 20 idle (historical) project threads: all 20 must succeed.
        for i in 1...20 {
            _ = try await sessions.start(AgentProjectStart(
                project: project, provider: .claude, parent: coordinator.session,
                caller: coordinator.session, title: "Thread \(i)"))
        }
        XCTAssertEqual(sessions.snapshots(project: project).count, 21)

        // Now mark 16 of them actively working; the 17th active start must be refused.
        let threads = sessions.snapshots(project: project).filter { $0.session != coordinator.session }
        for thread in threads.prefix(AgentSessions.maxOpenChildren) {
            _ = try await sessions.handle(.send(session: thread.session, text: "Work", model: nil))
        }
        do {
            _ = try await sessions.start(AgentProjectStart(
                project: project, provider: .claude, parent: coordinator.session,
                caller: coordinator.session, title: "Overflow"))
            XCTFail("expected concurrency cap error")
        } catch let error as ServiceError {
            XCTAssertEqual(error.code, .badRequest)
            XCTAssertTrue(error.message.contains("active threads"))
        }
    }

    func testSettingsSyncCoordinatorDefaultsPropagateAutoContinueAndSupportResetAndArchive() async throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        guard case .created(let descriptor, let created) = try request(client, .create(ProjectCreate(
            name: "Sync", coordinatorProvider: .claude, coordinatorModel: "sonnet")))
        else { return XCTFail() }
        let coordinator = try XCTUnwrap(created.config.coordinatorSession)
        let threadSnap = try await server.server.agents.start(AgentProjectStart(
            project: descriptor.id, provider: .claude, parent: coordinator, autoResume: false, title: "Child"))

        // Updating coordinator model + routing syncs to live coordinator and propagates autoContinue to threads.
        let routing = ProjectModelRouting.dynamicDefault
        guard case .snapshot(let updated) = try request(client, .update(ProjectUpdate(
            project: descriptor.id, coordinatorModel: "opus", coordinatorEffort: .high, routing: routing)))
        else { return XCTFail() }
        XCTAssertTrue(updated.config.autoContinueOnReset)
        XCTAssertEqual(updated.config.routing.rateLimitPolicy, .failoverThenWait)
        XCTAssertEqual(server.server.agents.snapshot(coordinator)?.model, "opus")
        XCTAssertEqual(server.server.agents.snapshot(coordinator)?.reasoningEffort, .high)
        XCTAssertEqual(server.server.agents.snapshot(coordinator)?.autoResume, true)
        XCTAssertEqual(server.server.agents.snapshot(threadSnap.session)?.autoResume, true,
                       "existing threads also receive the autoContinueOnReset update")

        // Append memory atomically.
        guard case .snapshot(let mem1) = try request(client, .appendMemory(
            project: descriptor.id, name: "MEMORY.md", content: "- Decision A")),
              case .snapshot(let mem2) = try request(client, .appendMemory(
            project: descriptor.id, name: "MEMORY.md", content: "- Decision B"))
        else { return XCTFail() }
        XCTAssertEqual(mem1.memory, "- Decision A")
        XCTAssertEqual(mem2.memory, "- Decision A\n- Decision B")

        // Archive and unarchive thread.
        guard case .threads(let archivedList) = try request(client, .archiveThread(
            project: descriptor.id, thread: threadSnap.session, archived: true)) else { return XCTFail() }
        XCTAssertEqual(archivedList.first(where: { $0.id == threadSnap.session })?.archived, true)
        guard case .threads(let unarchivedList) = try request(client, .archiveThread(
            project: descriptor.id, thread: threadSnap.session, archived: false)) else { return XCTFail() }
        XCTAssertEqual(unarchivedList.first(where: { $0.id == threadSnap.session })?.archived, false)

        // Reset coordinator creates a new coordinator session and replaces the pane.
        guard case .snapshot(let reset) = try request(client, .resetCoordinator(
            project: descriptor.id, carrySummary: false)) else { return XCTFail() }
        let newCoordinator = try XCTUnwrap(reset.config.coordinatorSession)
        XCTAssertNotEqual(newCoordinator, coordinator)
        XCTAssertEqual(server.server.agents.snapshot(coordinator)?.status, .closed)
        let panes = server.server.tabs.snapshot().repositories.first { $0.repository == descriptor.id }?.tabs.first?.panes ?? []
        XCTAssertEqual(panes.first?.content.agentSession, newCoordinator)
    }

    func testWorktreeThreadBelongsToProjectAndGetsProjectAndWorkingContext() async throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        guard case .created(let project, let created) = try request(client, .create(ProjectCreate(
            name: "Alpha", description: "Ship auth", instructions: "Stay focused.")))
        else { return XCTFail() }
        let coordinator = try XCTUnwrap(created.config.coordinatorSession)
        let parentDir = server.root.appendingPathComponent("repo-auth", isDirectory: true)
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let parentRepo = RepositoryDescriptor(directory: ServerPath(parentDir.path), name: "repo-auth")
        _ = try server.server.mutateRepository(RepositoryIntent(mutation: .create(parentRepo)))
        let workDir = server.root.appendingPathComponent("wt-auth", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let workRepo = RepositoryDescriptor(directory: ServerPath(workDir.path), name: "wt-auth",
                                            kind: .worktree, parentId: parentRepo.id)
        _ = try server.server.mutateRepository(RepositoryIntent(mutation: .create(workRepo)))

        let lane = ProjectLane(repository: parentRepo.id, worktree: workRepo.id, name: "wt-auth", directory: workDir.path,
                               branch: "wt-auth", base: "main")
        let started = try await server.server.agents.start(AgentProjectStart(
            project: project.id, lanes: [lane], provider: .claude,
            parent: coordinator, title: "Auth fix"))
        XCTAssertEqual(started.repository, workRepo.id)
        XCTAssertEqual(server.server.agents.projectId(of: started.session), project.id)

        guard case .threads(let listed) = try request(client, .listThreads(project: project.id)) else { return XCTFail() }
        let found = try XCTUnwrap(listed.first { $0.id == started.session })
        XCTAssertEqual(found.lanes, [lane])

        let context = server.server.agents.repositoryContext(workRepo.id, started.session)
        let text = AgentContext(place: .agentPane(agent: started.session.description), repository: context).text
        XCTAssertTrue(text.contains("thread of the project Alpha"))
        XCTAssertTrue(text.contains("Ship auth"))
        XCTAssertTrue(text.contains(workDir.path))
        XCTAssertTrue(text.contains("tab thread merge"), "a lane's thread leaves merging to its parent")
    }

    func testFanInGroupHoldsReportsUntilEverySiblingSettles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-fanin-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sent = LockedBox<[(SessionId, String)]>([])
        let emitters = LockedBox<[SessionId: @Sendable (AgentRuntimeEvent) -> Void]>([:])
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                         factory: { _, _, _, emit in
                                             FanInRuntime(sent: sent, emitters: emitters, emit: emit)
                                         })
        defer { sessions.shutdown() }

        let project = RepositoryId()
        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        let a = try await sessions.start(AgentProjectStart(
            project: project, provider: .claude, parent: coordinator.session, caller: coordinator.session,
            title: "Part A", group: "batch-1", notify: .onAllDone))
        let b = try await sessions.start(AgentProjectStart(
            project: project, provider: .codex, parent: coordinator.session, caller: coordinator.session,
            title: "Part B", group: "batch-1", notify: .onAllDone))

        _ = try await sessions.handle(.send(session: a.session, text: "Do A", model: nil), caller: coordinator.session)
        _ = try await sessions.handle(.send(session: b.session, text: "Do B", model: nil), caller: coordinator.session)
        try await waitUntil {
            let threads = Set(sent.get().map(\.0))
            return threads.contains(a.session) && threads.contains(b.session)
        }

        // Thread A finishes while Thread B is still working: coordinator must NOT be woken yet.
        emitters.get()[a.session]?(.textDelta(id: "a1", text: "Result A"))
        emitters.get()[a.session]?(.status(.idle))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(sent.get().filter { $0.0 == coordinator.session }.count, 0,
                       "onAllDone holds the report until sibling B finishes")

        // Now Thread B finishes: coordinator gets ONE combined digest covering both A and B.
        emitters.get()[b.session]?(.textDelta(id: "b1", text: "Result B"))
        emitters.get()[b.session]?(.status(.idle))
        try await waitUntil { !sent.get().filter { $0.0 == coordinator.session }.isEmpty }
        // A second, separate report would arrive just after the first.
        try await Task.sleep(for: .milliseconds(200))
        let coordinatorMessages = sent.get().filter { $0.0 == coordinator.session }.map(\.1)
        XCTAssertEqual(coordinatorMessages.count, 1)
        let digest = try XCTUnwrap(coordinatorMessages.first)
        XCTAssertTrue(digest.contains("Thread group \"batch-1\" settled (2/2 finished)"))
        XCTAssertTrue(digest.contains("Result A"))
        XCTAssertTrue(digest.contains("Result B"))
    }

    func testQueuedReportsCoalesceIntoOneCoordinatorTurn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-coalesce-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sent = LockedBox<[(SessionId, String)]>([])
        let emitters = LockedBox<[SessionId: @Sendable (AgentRuntimeEvent) -> Void]>([:])
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                         factory: { _, _, _, emit in
                                             FanInRuntime(sent: sent, emitters: emitters, emit: emit)
                                         })
        defer { sessions.shutdown() }

        let project = RepositoryId()
        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        let a = try await sessions.start(AgentProjectStart(
            project: project, provider: .claude, parent: coordinator.session, caller: coordinator.session, title: "Alpha"))
        let b = try await sessions.start(AgentProjectStart(
            project: project, provider: .codex, parent: coordinator.session, caller: coordinator.session, title: "Beta"))

        // Coordinator is busy working while both children finish.
        _ = try await sessions.handle(.send(session: coordinator.session, text: "Coordinate", model: nil))
        _ = try await sessions.handle(.send(session: a.session, text: "Run A", model: nil), caller: coordinator.session)
        _ = try await sessions.handle(.send(session: b.session, text: "Run B", model: nil), caller: coordinator.session)
        try await waitUntil {
            let threads = Set(sent.get().map(\.0))
            return threads.isSuperset(of: [coordinator.session, a.session, b.session])
        }

        emitters.get()[a.session]?(.textDelta(id: "a1", text: "Alpha done"))
        emitters.get()[a.session]?(.status(.idle))
        emitters.get()[b.session]?(.textDelta(id: "b1", text: "Beta done"))
        emitters.get()[b.session]?(.status(.idle))
        try await Task.sleep(for: .milliseconds(150))

        // Now coordinator finishes its own turn: both queued reports coalesce into ONE single turn!
        emitters.get()[coordinator.session]?(.status(.idle))
        try await waitUntil { sent.get().filter { $0.0 == coordinator.session }.count >= 2 }
        // A third, uncoalesced turn would arrive just after the digest.
        try await Task.sleep(for: .milliseconds(200))

        let coordinatorTurns = sent.get().filter { $0.0 == coordinator.session }.map(\.1)
        XCTAssertEqual(coordinatorTurns.count, 2, "1 initial turn + 1 coalesced digest turn for both children")
        let combined = try XCTUnwrap(coordinatorTurns.last)
        XCTAssertTrue(combined.contains("Updates from 2 agents"))
        XCTAssertTrue(combined.contains("Alpha done"))
        XCTAssertTrue(combined.contains("Beta done"))
    }

    func testStoreWatchesDiskEditsAndBumpsRevision() async throws {
        let store = try makeStore()
        let revisions = LockedBox<[UInt64]>([])
        store.onChange = { rev in revisions.set(revisions.get() + [rev]) }
        let id = RepositoryId()
        let folder = try store.create(ProjectConfig(project: id, name: "Watch"))
        let afterCreate = revisions.get().count
        // Wait past the 0.5s self-write suppression window, then simulate an agent writing MEMORY.md on disk.
        try await Task.sleep(for: .milliseconds(600))
        try Data("Agent note on disk".utf8).write(to: folder.appendingPathComponent("MEMORY.md"))
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertGreaterThan(revisions.get().count, afterCreate, "disk edit triggers a projects revision bump")
    }

    func testAutomaticRateLimitFailoverHandsOffAndPreservesCoordinatorReport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-failover-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sent = LockedBox<[(SessionId, AgentChatProvider, String)]>([])
        let emitters = LockedBox<[SessionId: @Sendable (AgentRuntimeEvent) -> Void]>([:])
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in root.path },
                                         factory: { provider, _, _, emit in
                                             FailoverRuntime(provider: provider, sent: sent, emitters: emitters, emit: emit)
                                         })
        defer { sessions.shutdown() }

        let project = RepositoryId()
        sessions.rateLimitFailover = { _, _, _, _ in
            ModelRouteDecision(provider: .codex, providerID: nil, model: "gpt-5.5", effort: .medium,
                               profile: .balanced, reason: "failover from Claude · Codex · gpt-5.5")
        }
        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        let child = try await sessions.start(AgentProjectStart(
            project: project, provider: .claude, parent: coordinator.session, caller: coordinator.session,
            autoResume: true, title: "Migrate"))
        _ = try await sessions.handle(.send(session: child.session, text: "Run migration", model: nil), caller: coordinator.session)

        // Claude hits a rate limit mid-turn: failover switches to Codex without sending a premature failure report.
        emitters.get()[child.session]?(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: Date().addingTimeInterval(3600), message: "Usage limit reached")))
        emitters.get()[child.session]?(.failure("Usage limit reached"))
        try await waitUntil { sent.get().filter { $0.0 == child.session }.count >= 2 }

        XCTAssertEqual(sent.get().filter { $0.0 == coordinator.session }.count, 0,
                       "coordinator must not receive a false failure while failover runs")
        let childSends = sent.get().filter { $0.0 == child.session }
        XCTAssertEqual(childSends.count, 2)
        XCTAssertEqual(childSends.last?.1, .codex, "second attempt runs on failover provider Codex")

        // Codex completes the task: coordinator receives the final success report!
        emitters.get()[child.session]?(.textDelta(id: "done", text: "Migration complete"))
        emitters.get()[child.session]?(.status(.idle))
        try await waitUntil { !sent.get().filter { $0.0 == coordinator.session }.isEmpty }
        let reports = sent.get().filter { $0.0 == coordinator.session }.map(\.2)
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports.first?.contains("Migration complete") == true)
    }

    func testContextDeltaDeliversUpdatedProjectInstructionsToRunningCoordinator() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-delta-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(root: root.appendingPathComponent("projects", isDirectory: true))
        let project = RepositoryId()
        _ = try store.create(ProjectConfig(project: project, name: "Live", instructions: "Rule v1"))

        let sent = LockedBox<[(SessionId, String)]>([])
        let emitters = LockedBox<[SessionId: @Sendable (AgentRuntimeEvent) -> Void]>([:])
        let sessions = try AgentSessions(root: root, repositoryDirectory: { _ in store.folder(project).path },
                                         factory: { _, _, _, emit in
                                             FanInRuntime(sent: sent, emitters: emitters, emit: emit)
                                         })
        defer { sessions.shutdown() }
        let tracker = ProjectContextTracker()
        sessions.projectContextUpdate = { id, session in
            Server.projectContextDelta(store, project: id, session: session, tracker: tracker)
        }

        let coordinator = try await sessions.start(AgentProjectStart(project: project, provider: .claude))
        _ = try await sessions.handle(.send(session: coordinator.session, text: "Turn 1", model: nil))
        emitters.get()[coordinator.session]?(.status(.idle))
        try await Task.sleep(for: .milliseconds(50))

        // Update INSTRUCTIONS.md and MEMORY.md while the coordinator stays warm.
        _ = try store.update(project) { $0.instructions = "Rule v2" }
        try store.writeMemory(project, name: "MEMORY.md", content: "Key fact")

        _ = try await sessions.handle(.send(session: coordinator.session, text: "Turn 2", model: nil))
        let secondPrompt = try XCTUnwrap(sent.get().last?.1)
        XCTAssertTrue(secondPrompt.contains("<project-context-updated>"))
        XCTAssertTrue(secondPrompt.contains("Rule v2"))
        XCTAssertTrue(secondPrompt.contains("Key fact"))
        XCTAssertTrue(secondPrompt.hasSuffix("Turn 2"))
        emitters.get()[coordinator.session]?(.status(.idle))
        try await Task.sleep(for: .milliseconds(50))

        // The coordinator's own memory write isn't echoed back to it.
        try store.writeMemory(project, name: "MEMORY.md", content: "Key fact\nOwn note")
        tracker.recordMemoryWrite(project: project, session: coordinator.session, memory: try store.snapshot(project).memory)
        _ = try await sessions.handle(.send(session: coordinator.session, text: "Turn 3", model: nil))
        XCTAssertEqual(sent.get().last?.1, "Turn 3", "nothing but its own write changed")
        emitters.get()[coordinator.session]?(.status(.idle))
        try await Task.sleep(for: .milliseconds(50))

        // Only the section that changed is delivered.
        _ = try store.update(project) { $0.instructions = "Rule v3" }
        _ = try await sessions.handle(.send(session: coordinator.session, text: "Turn 4", model: nil))
        let fourthPrompt = try XCTUnwrap(sent.get().last?.1)
        XCTAssertTrue(fourthPrompt.contains("Rule v3"))
        XCTAssertFalse(fourthPrompt.contains("Key fact"), "unchanged memory isn't repeated")
        XCTAssertTrue(fourthPrompt.hasSuffix("Turn 4"))
    }

    func testContextTrackerSendsOnlyChangedSectionsAndSkipsTheWritersOwnMemory() throws {
        let store = try makeStore()
        let project = RepositoryId()
        _ = try store.create(ProjectConfig(project: project, name: "Live", description: "Goal", instructions: "Rule v1"))
        let tracker = ProjectContextTracker()
        let writer = SessionId(), reader = SessionId()
        func update(_ session: SessionId) -> (fingerprint: String, delta: String)? {
            Server.projectContextDelta(store, project: project, session: session, tracker: tracker)
        }
        // A cold session hears everything it has; empty sections are left out.
        let cold = try XCTUnwrap(update(writer))
        XCTAssertTrue(cold.delta.contains("Rule v1"))
        XCTAssertFalse(cold.delta.contains("now empty"))
        _ = update(reader)
        XCTAssertNil(update(writer), "nothing changed")

        try store.writeMemory(project, name: "MEMORY.md", content: "Decided: weekly releases")
        tracker.recordMemoryWrite(project: project, session: writer, memory: try store.snapshot(project).memory)
        XCTAssertNil(update(writer), "a writer isn't told of its own write")
        let read = try XCTUnwrap(update(reader))
        XCTAssertTrue(read.delta.contains("weekly releases"))
        XCTAssertFalse(read.delta.contains("Rule v1"), "unchanged instructions aren't repeated")
        XCTAssertFalse(read.delta.contains("## Project goal"))

        // Another change after the write reaches the writer, without its memory; each delta is new.
        _ = try store.update(project) { $0.instructions = "Rule v2" }
        let changed = try XCTUnwrap(update(writer))
        XCTAssertTrue(changed.delta.contains("Rule v2"))
        XCTAssertFalse(changed.delta.contains("weekly releases"))
        XCTAssertNotEqual(changed.fingerprint, cold.fingerprint)
        // A cleared section says so.
        _ = try store.update(project) { $0.instructions = "" }
        XCTAssertTrue(try XCTUnwrap(update(writer)).delta.contains("instructions are now empty"))
    }

    // MARK: Thread management

    func testUserStartedThreadsReportToTheCoordinatorOnlyWhenAsked() async throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        guard case .created(let descriptor, let snapshot) = try request(client, .create(ProjectCreate(name: "Work")))
        else { return XCTFail() }
        let coordinator = try XCTUnwrap(snapshot.config.coordinatorSession)
        let config = try server.server.projectStore.config(descriptor.id)
        let worker = try await server.server.agents.start(AgentProjectStart(project: descriptor.id, provider: .claude,
                                                                            parent: coordinator, title: "Worker"))
        func plan(_ report: Bool?, caller: SessionId?) throws -> Server.ThreadPlan {
            try server.server.planThread(ProjectThreadCreate(project: descriptor.id, prompt: "Do X",
                                                             reportToCoordinator: report),
                                         config: config, caller: caller)
        }
        let byUser = try plan(nil, caller: nil)
        XCTAssertNil(byUser.parent, "a thread the user starts doesn't wake the coordinator")
        XCTAssertNil(byUser.reportTo)
        let reporting = try plan(true, caller: nil)
        XCTAssertEqual(reporting.parent, coordinator)
        XCTAssertEqual(reporting.reportTo, coordinator)

        let byCoordinator = try plan(nil, caller: coordinator)
        XCTAssertEqual(byCoordinator.parent, coordinator)
        XCTAssertEqual(byCoordinator.reportTo, coordinator)
        let byThread = try plan(nil, caller: worker.session)
        XCTAssertEqual(byThread.parent, worker.session, "a delegating thread is its sub-thread's parent")
        XCTAssertEqual(byThread.reportTo, worker.session)
        let quiet = try plan(false, caller: worker.session)
        XCTAssertEqual(quiet.parent, worker.session)
        XCTAssertNil(quiet.reportTo)
    }

    func testCompareRefusesAnUnknownProviderBeforeStartingAnyThread() throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        guard case .created(let descriptor, _) = try request(client, .create(ProjectCreate(name: "Cmp")))
        else { return XCTFail() }
        let before = server.server.agents.snapshots(project: descriptor.id).map(\.session)
        XCTAssertEqual(try errorCode(client, .compareThreads(
            project: descriptor.id, title: nil, prompt: "Review", providers: ["claude", "no-such-provider"],
            model: nil, effort: nil, group: nil, notify: nil, repositories: [], worktree: "review")), .badRequest)
        XCTAssertEqual(server.server.agents.snapshots(project: descriptor.id).map(\.session), before,
                       "the first provider's thread never started")
        XCTAssertEqual(server.server.catalog.repositories().filter { $0.kind == .worktree }, [], "no worktree was made")
    }

    func testDeleteThreadForgetsAnIdleThreadButNotTheCoordinator() async throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        guard case .created(let descriptor, let snapshot) = try request(client, .create(ProjectCreate(name: "Del")))
        else { return XCTFail() }
        let coordinator = try XCTUnwrap(snapshot.config.coordinatorSession)
        let thread = try await server.server.agents.start(AgentProjectStart(project: descriptor.id, provider: .claude,
                                                                            parent: coordinator, title: "Done"))
        let kept = try await server.server.agents.start(AgentProjectStart(project: descriptor.id, provider: .claude,
                                                                          parent: coordinator, title: "Kept"))
        // Only the project's agents or the user may delete its threads.
        let outsider = SessionId()
        _ = try await server.server.agents.handle(.create(session: outsider, repository: try client.home(), provider: .claude))
        XCTAssertThrowsError(try server.server.project(.deleteThread(project: descriptor.id, thread: thread.session,
                                                                     force: false), caller: outsider)) { error in
            XCTAssertEqual((error as? ServiceError)?.code, .unauthorized)
        }
        XCTAssertEqual(try errorCode(client, .deleteThread(project: descriptor.id, thread: coordinator, force: true)),
                       .badRequest, "the coordinator is reset, not deleted")

        guard case .threads(let threads) = try request(client, .deleteThread(project: descriptor.id,
                                                                             thread: thread.session, force: false))
        else { return XCTFail() }
        XCTAssertEqual(threads.map(\.id), [kept.session])
        XCTAssertNil(server.server.agents.projectThreads(project: descriptor.id).first { $0.snapshot.session == thread.session })
        XCTAssertEqual(try errorCode(client, .deleteThread(project: descriptor.id, thread: thread.session, force: false)),
                       .unknownSession)
    }

    func testFollowUpKeepsTheThreadsModelUnlessRerouted() async throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        guard case .created(let descriptor, let snapshot) = try request(client, .create(ProjectCreate(name: "Send")))
        else { return XCTFail() }
        let coordinator = try XCTUnwrap(snapshot.config.coordinatorSession)
        let thread = try await server.server.agents.start(AgentProjectStart(
            project: descriptor.id, provider: .claude, model: "sonnet", effort: .high, parent: coordinator, title: "T"))
        func followUp(profile: ProjectModelProfile? = nil, model: String? = nil,
                      to session: SessionId? = nil) throws -> AgentChatRequest {
            try server.server.followUpRequest(project: descriptor.id, thread: session ?? thread.session, prompt: "Next",
                                              profile: profile, provider: nil, providerID: nil, model: model,
                                              effort: nil, excludeProviders: nil, caller: coordinator)
        }
        XCTAssertEqual(try followUp(), .send(session: thread.session, text: "Next", model: "sonnet", reasoningEffort: .high))
        XCTAssertEqual(try followUp(model: "opus"),
                       .send(session: thread.session, text: "Next", model: "opus", reasoningEffort: .high))
        // A profile reroutes through the project's router, naming the provider to move to.
        guard case .send(_, _, let model, _, let provider, _, _) = try followUp(profile: .deep, model: "opus")
        else { return XCTFail() }
        XCTAssertEqual(provider, .claude)
        XCTAssertEqual(model, "opus")
        XCTAssertThrowsError(try followUp(to: coordinator)) { error in
            XCTAssertEqual((error as? ServiceError)?.code, .badRequest)
        }
        XCTAssertEqual(try errorCode(client, .sendThread(project: descriptor.id, thread: SessionId(), prompt: "x",
                                                         profile: nil, provider: nil, providerID: nil, model: nil,
                                                         effort: nil, excludeProviders: nil)), .unknownSession)
    }

    // MARK: Helpers

    /// Waits for work the sessions queue does asynchronously; slower machines take longer.
    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func makeStore() throws -> ProjectStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return ProjectStore(root: root.appendingPathComponent("projects", isDirectory: true))
    }

    private func request(_ client: CoreTestClient, _ request: ProjectRequest) throws -> ProjectReply {
        let reply = try client.request(.project(request))
        guard case .project(let result) = reply else { throw CoreTestError.unexpected("\(reply)") }
        return result
    }

    private func errorCode(_ client: CoreTestClient, _ request: ProjectRequest) throws -> ErrorCode? {
        let reply = try client.request(.project(request))
        guard case .error(let error) = reply else { return nil }
        return error.code
    }
}
