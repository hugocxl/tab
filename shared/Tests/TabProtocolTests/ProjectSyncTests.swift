import XCTest
@testable import TabProtocol

/// A client that applies every `ProjectSync` ends with exactly what the server has, whatever
/// changed in between.
final class ProjectSyncTests: XCTestCase {
    private func snapshot(_ project: ProjectId, name: String = "P", revision: UInt64 = 1, memory: String = "") -> ProjectSnapshot {
        ProjectSnapshot(revision: revision, config: ProjectConfig(project: project, name: name), memory: memory)
    }

    private func thread(_ title: String, id: SessionId = SessionId(), at seconds: TimeInterval) -> ProjectThread {
        ProjectThread(id: id, title: title, provider: .claude, status: .idle, updatedAt: Date(timeIntervalSince1970: seconds))
    }

    func testAClientFollowsEveryKindOfChange() {
        let (a, b, c) = (ProjectId(), ProjectId(), ProjectId())
        let (one, two, three) = (thread("One", at: 30), thread("Two", at: 20), thread("Three", at: 10))
        let first = ProjectSyncState(cursor: "1", projects: [snapshot(a), snapshot(b)], threads: [a: [one, two, three], b: []])
        var client = ProjectSyncState()
        let everything = first.changes(since: nil)
        XCTAssertTrue(everything.full)
        client.apply(everything)
        XCTAssertEqual(client, first)

        // Three moves to the top, two goes, four starts; b goes and c is new; a's memory changed.
        let moved = thread("Three again", id: three.id, at: 40), four = thread("Four", at: 25)
        let second = ProjectSyncState(cursor: "2", projects: [snapshot(a, memory: "New"), snapshot(c)],
                                      threads: [a: [moved, one, four], c: []])
        let changes = second.changes(since: first)
        XCTAssertFalse(changes.full)
        XCTAssertEqual(changes.removed, [b])
        XCTAssertEqual(changes.threads.first?.changed.map(\.title), ["Three again", "Four"], "One is unchanged, so it isn't sent")
        XCTAssertEqual(changes.threads.first?.removed, [two.id])
        client.apply(changes)
        XCTAssertEqual(client, second)
    }

    func testAnotherProjectsChangeSendsNothing() {
        let project = ProjectId()
        let before = ProjectSyncState(cursor: "1", projects: [snapshot(project, revision: 1)], threads: [project: [thread("T", at: 1)]])
        let after = ProjectSyncState(cursor: "1", projects: [snapshot(project, revision: 9)], threads: before.threads)
        XCTAssertTrue(after.changes(since: before).isEmpty, "only the shared revision differs")
    }

    func testAFullSyncForgetsWhatTheServerNoLongerHas() {
        let (old, new) = (ProjectId(), ProjectId())
        var client = ProjectSyncState(cursor: "gone-7", projects: [snapshot(old)], threads: [old: [thread("T", at: 1)]])
        let server = ProjectSyncState(cursor: "back-1", projects: [snapshot(new)], threads: [new: []])
        client.apply(server.changes(since: nil))
        XCTAssertEqual(client, server)
    }
}
