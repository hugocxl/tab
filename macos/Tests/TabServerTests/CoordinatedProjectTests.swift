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

final class CoordinatedProjectTests: XCTestCase {
    // MARK: Store

    func testTheStoreKeepsSettingsInstructionsAndMemoryOnDisk() throws {
        let store = try makeStore()
        let revisions = LockedBox<[UInt64]>([])
        store.onChange = { revision in revisions.set(revisions.get() + [revision]) }
        let id = ProjectId()
        let folder = try store.create(CoordinatedProjectConfig(project: id, name: "Launch", description: "Ship it",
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
        let id = ProjectId()
        try store.create(CoordinatedProjectConfig(project: id, name: "Docs"))
        try store.writeMemory(id, name: CoordinatedProjectFile.mainMemory, content: "Main memory")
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
        let id = ProjectId()
        let folder = try store.create(CoordinatedProjectConfig(project: id, name: "Safe"))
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
        let shared = AgentContext.Project.Coordinated(isCoordinator: true, description: "Launch the beta",
                                                      instructions: "Write plainly.", memory: "Beta date: March",
                                                      memoryFiles: ["risks.md"], contextFiles: ["spec.pdf"])
        let coordinator = AgentContext(place: .agentPane(agent: "a"), project: AgentContext.Project(
            name: "Beta", directory: "/p/beta", kind: .coordinated(shared))).text
        XCTAssertTrue(coordinator.contains("coordinator of the project Beta"))
        XCTAssertTrue(coordinator.contains("tab thread new"))
        XCTAssertTrue(coordinator.contains("tab agent list --children"))
        XCTAssertTrue(coordinator.contains("MEMORY.md"))
        XCTAssertFalse(coordinator.contains("tab pane new terminal"), "a coordinated project has no panes to open")

        var threadInfo = shared
        threadInfo.isCoordinator = false
        let thread = AgentContext(place: .agentPane(agent: "b"), project: AgentContext.Project(
            name: "Beta", directory: "/p/beta", kind: .coordinated(threadInfo))).text
        XCTAssertTrue(thread.contains("thread of the project Beta"))
        XCTAssertFalse(thread.contains("tab thread new"))
        XCTAssertFalse(thread.contains("tab pane new"))
        for text in [coordinator, thread] {
            XCTAssertTrue(text.contains("## Project goal\n\nLaunch the beta"))
            XCTAssertTrue(text.contains("## Project instructions\n\nWrite plainly."))
            XCTAssertTrue(text.contains("Beta date: March"))
            XCTAssertTrue(text.contains("`risks.md`"))
            XCTAssertTrue(text.contains("## Shared context files"))
            XCTAssertTrue(text.contains("`spec.pdf`"))
        }

        let empty = AgentContext(place: .agentPane(agent: "c"), project: AgentContext.Project(
            name: "Bare", directory: "/p/bare", kind: .coordinated(.init(isCoordinator: false)))).text
        for section in ["## Project goal", "## Project instructions", "## Project memory", "## Shared context files"] {
            XCTAssertFalse(empty.contains(section), "empty sections are left out")
        }
    }

    func testAThreadStartsUnderItsParentWithItsProviderAndTitle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coordinated-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtimes = ContextRuntimes()
        let sessions = try AgentSessions(root: root, projectDirectory: { _ in root.path },
                                         factory: { _, _, _, _ in runtimes.make() })
        defer { sessions.shutdown() }
        let project = ProjectId()
        let coordinator = AgentProjectStart(project: project, provider: .claude)
        sessions.projectContext = { id, session in
            AgentContext.Project(name: "Beta", directory: root.path,
                                 kind: .coordinated(.init(isCoordinator: session == coordinator.session)))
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
        _ = try await sessions.handle(.create(session: outsider, project: ProjectId(), provider: .claude))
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
        let created = try request(client, .create(CoordinatedProjectCreate(
            name: " Launch ", description: "Ship the beta", instructions: "Be brief.", coordinatorProvider: .claude,
            coordinatorModel: "opus")))
        guard case .created(let descriptor, let snapshot) = created else { return XCTFail("\(created)") }
        XCTAssertEqual(descriptor.kind, .coordinated)
        XCTAssertEqual(descriptor.name, "Launch")
        XCTAssertEqual(snapshot.config.name, "Launch")
        let coordinator = try XCTUnwrap(snapshot.config.coordinatorSession)
        XCTAssertEqual(server.server.agents.snapshot(coordinator)?.model, "opus")
        XCTAssertEqual(server.server.agents.snapshot(coordinator)?.accessMode, .fullAccess)
        let tabs = server.server.tabs.snapshot().projects.first { $0.project == descriptor.id }?.tabs ?? []
        XCTAssertEqual(tabs.count, 1)
        XCTAssertEqual(tabs.first?.panes.first?.content, .agent(session: coordinator, provider: .claude))
        _ = try client.wait("a change event") {
            client.events.first { if case .changed(.coordinatedProjects, _) = $0 { true } else { false } }
        }

        guard case .list(let projects) = try request(client, .list) else { return XCTFail() }
        XCTAssertEqual(projects.map(\.config.project), [descriptor.id])

        let renamed = try request(client, .update(CoordinatedProjectUpdate(project: descriptor.id, name: "Beta",
                                                                           instructions: "Be kind.", clearCoordinatorModel: true)))
        guard case .snapshot(let updated) = renamed else { return XCTFail("\(renamed)") }
        XCTAssertEqual(updated.config.name, "Beta")
        XCTAssertEqual(updated.config.instructions, "Be kind.")
        XCTAssertNil(updated.config.coordinatorModel)
        XCTAssertEqual(try server.server.catalog.project(descriptor.id).name, "Beta", "the catalog is renamed too")

        guard case .snapshot = try request(client, .writeMemory(project: descriptor.id, name: "MEMORY.md", content: "Remember")),
              case .fileContent(_, let data) = try request(client, .readFile(project: descriptor.id, kind: .memory, name: "MEMORY.md"))
        else { return XCTFail() }
        XCTAssertEqual(data, Data("Remember".utf8))
        XCTAssertEqual(try errorCode(client, .readFile(project: descriptor.id, kind: .contextFile, name: "../project.json")), .badPath)
        // An ordinary project isn't a coordinated one.
        XCTAssertEqual(try errorCode(client, .read(project: try client.home())), .badRequest)

        let folder = server.server.coordinatedProjects.folder(descriptor.id)
        guard case .deleted(let deleted) = try request(client, .delete(project: descriptor.id)) else { return XCTFail() }
        XCTAssertEqual(deleted, descriptor.id)
        XCTAssertThrowsError(try server.server.catalog.project(descriptor.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(server.server.agents.snapshot(coordinator)?.status, .closed, "its agents stop with it")
        XCTAssertNil(server.server.tabs.snapshot().projects.first { $0.project == descriptor.id })
    }

    func testThreadsListUnderTheCoordinatorNewestFirst() async throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        guard case .created(let descriptor, let snapshot) = try request(client, .create(CoordinatedProjectCreate(name: "Work")))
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
        // Threads start only in a coordinated project the server has.
        XCTAssertEqual(try errorCode(client, .createThread(CoordinatedProjectThreadCreate(project: ProjectId(), prompt: "x"))),
                       .unknownProject)
    }

    func testAnImportTakesOnlyTheServersOwnUploads() throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        guard case .created(let descriptor, _) = try request(client, .create(CoordinatedProjectCreate(name: "Files")))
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

    // MARK: Helpers

    private func makeStore() throws -> CoordinatedProjectStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coordinated-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return CoordinatedProjectStore(root: root.appendingPathComponent("projects", isDirectory: true))
    }

    private func request(_ client: CoreTestClient, _ request: CoordinatedProjectRequest) throws -> CoordinatedProjectReply {
        let reply = try client.request(.coordinatedProject(request))
        guard case .coordinatedProject(let result) = reply else { throw CoreTestError.unexpected("\(reply)") }
        return result
    }

    private func errorCode(_ client: CoreTestClient, _ request: CoordinatedProjectRequest) throws -> ErrorCode? {
        let reply = try client.request(.coordinatedProject(request))
        guard case .error(let error) = reply else { return nil }
        return error.code
    }
}
