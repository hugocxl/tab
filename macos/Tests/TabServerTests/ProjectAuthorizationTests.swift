import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

/// An agent works only in its own project: it can't see, read, change or start threads in another.
final class ProjectAuthorizationTests: XCTestCase {
    func testAForeignAgentCantReachAnotherProject() async throws {
        let server = try CoreTestServer()
        let client = try server.connect()
        guard case .project(.created(let mine, let mineSnapshot)) = try client.request(.project(.create(ProjectCreate(name: "Mine")))),
              case .project(.created(let theirs, _)) = try client.request(.project(.create(ProjectCreate(name: "Theirs"))))
        else { return XCTFail("projects not created") }
        let coordinator = try XCTUnwrap(mineSnapshot.config.coordinatorSession)
        try server.server.projectStore.writeMemory(theirs.id, name: ProjectFile.mainMemory, content: "Their secret")
        try server.server.projectStore.addContextFile(theirs.id, name: "plan.md", data: Data("Their plan".utf8))

        let target = theirs.id
        let refused: [ProjectRequest] = [
            .read(project: target),
            .listThreads(project: target),
            .readFile(project: target, kind: .memory, name: ProjectFile.mainMemory),
            .readFile(project: target, kind: .contextFile, name: "plan.md"),
            .writeMemory(project: target, name: ProjectFile.mainMemory, content: "Overwritten"),
            .appendMemory(project: target, name: ProjectFile.mainMemory, content: "Appended"),
            .deleteFile(project: target, kind: .contextFile, name: "plan.md"),
            .uploadContextFile(project: target, name: "drop.md", data: Data("x".utf8)),
            .createThread(ProjectThreadCreate(project: target, prompt: "Work", worktree: "lane")),
            .createThread(ProjectThreadCreate(project: target, prompt: "Work", worktree: "lane", after: [SessionId()])),
            .startThread(project: target, thread: SessionId()),
            .compareThreads(project: target, title: nil, prompt: "Work", providers: ["claude"], model: nil, effort: nil,
                            group: nil, notify: nil, repositories: [], worktree: "cmp"),
        ]
        let threadsBefore = server.server.agents.snapshots(project: target).map(\.session)
        for request in refused {
            XCTAssertThrowsError(try server.server.project(request, caller: coordinator), "\(request)") { error in
                XCTAssertEqual((error as? ServiceError)?.code, .unauthorized, "\(request)")
            }
        }
        XCTAssertEqual(try server.server.projectStore.read(target, kind: .memory, name: ProjectFile.mainMemory),
                       Data("Their secret".utf8))
        XCTAssertEqual(try server.server.projectStore.read(target, kind: .contextFile, name: "plan.md"), Data("Their plan".utf8))
        XCTAssertEqual(try server.server.projectStore.snapshot(target).contextFiles.map(\.name), ["plan.md"])
        XCTAssertEqual(server.server.agents.snapshots(project: target).map(\.session), threadsBefore, "no thread started")
        XCTAssertEqual(server.server.catalog.repositories().filter { $0.kind == .worktree }, [], "no lane was made")

        // Listing shows the agent only its own project; the user sees both.
        guard case .list(let listed) = try server.server.project(.list, caller: coordinator) else { return XCTFail() }
        XCTAssertEqual(listed.map(\.config.project), [mine.id])
        guard case .list(let all) = try server.server.project(.list, caller: nil) else { return XCTFail() }
        XCTAssertEqual(Set(all.map(\.config.project)), [mine.id, theirs.id])

        // Following every project is the user's alone.
        XCTAssertThrowsError(try server.server.project(.sync(cursor: nil), caller: coordinator)) { error in
            XCTAssertEqual((error as? ServiceError)?.code, .unauthorized)
        }

        // An agent outside every project sees none.
        let outsider = SessionId()
        _ = try await server.server.agents.handle(.create(session: outsider, repository: try client.home(), provider: .claude))
        guard case .list(let none) = try server.server.project(.list, caller: outsider) else { return XCTFail() }
        XCTAssertEqual(none, [])
        XCTAssertThrowsError(try server.server.project(.read(project: mine.id), caller: outsider))

        // Its own project still works.
        guard case .snapshot = try server.server.project(.writeMemory(project: mine.id, name: ProjectFile.mainMemory,
                                                                      content: "Mine"), caller: coordinator),
              case .fileContent(_, let data) = try server.server.project(
                  .readFile(project: mine.id, kind: .memory, name: ProjectFile.mainMemory), caller: coordinator)
        else { return XCTFail() }
        XCTAssertEqual(data, Data("Mine".utf8))
    }
}
