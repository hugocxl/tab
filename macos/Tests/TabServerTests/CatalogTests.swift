import Foundation
import TabProtocol
import XCTest
@testable import TabServer

final class CatalogTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try makeShortTemporaryFolder()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func open() throws -> Catalog {
        try Catalog(directory: root, homeDirectory: root.path, hasSavedScreen: { _ in false })
    }

    private func folder(_ name: String) throws -> ServerPath {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return ServerPath(url.path)
    }

    func testRepositoriesAndHomeSurviveReopening() throws {
        let catalog = try open()
        let home = catalog.homeId
        let repository = RepositoryDescriptor.new(directory: try folder("app"))
        _ = try catalog.mutate(RepositoryIntent(mutation: .create(repository)))
        _ = try catalog.mutate(RepositoryIntent(mutation: .rename(repository: repository.id, name: "App")))

        let reopened = try open()
        XCTAssertEqual(reopened.homeId, home)
        XCTAssertEqual(reopened.serverId, catalog.serverId, "the server keeps its identity")
        XCTAssertEqual(try reopened.repository(repository.id).name, "App")
        XCTAssertTrue(try reopened.repository(home).home)
    }

    func testHomeCantBeRemovedAndHasNoWorktrees() throws {
        let catalog = try open()
        XCTAssertThrowsError(try catalog.mutate(RepositoryIntent(mutation: .delete(catalog.homeId))))
        var worktree = RepositoryDescriptor.new(directory: try folder("wt"))
        worktree.kind = .worktree
        worktree.parentId = catalog.homeId
        XCTAssertThrowsError(try catalog.addWorktree(worktree))
        XCTAssertNoThrow(try catalog.repository(catalog.homeId))
    }

    func testARetriedMutationIsAppliedOnce() throws {
        let catalog = try open()
        let intent = RepositoryIntent(mutation: .create(RepositoryDescriptor.new(directory: try folder("once"))))
        let revision = try catalog.mutate(intent)
        XCTAssertEqual(try catalog.mutate(intent), revision)
        XCTAssertEqual(catalog.repositories().count, 2)
    }

    func testARepositoryNeedsAnExistingFolder() throws {
        let catalog = try open()
        let missing = RepositoryDescriptor.new(directory: ServerPath(root.appendingPathComponent("missing").path))
        XCTAssertThrowsError(try catalog.mutate(RepositoryIntent(mutation: .create(missing))))
    }

    func testAGoneWorktreeIsForgottenWithItsSessions() throws {
        let catalog = try open()
        let parent = RepositoryDescriptor.new(directory: try folder("repo"))
        _ = try catalog.mutate(RepositoryIntent(mutation: .create(parent)))
        func worktree(_ name: String) throws -> RepositoryDescriptor {
            var repository = RepositoryDescriptor.new(directory: try folder(name))
            repository.kind = .worktree
            repository.parentId = parent.id
            try catalog.addWorktree(repository)
            return repository
        }
        let empty = try worktree("empty")
        let used = try worktree("used")
        try catalog.reserve(OperationId(), SessionInfo(repository: used.id, id: SessionId(), directory: used.directory))
        try FileManager.default.removeItem(atPath: empty.directory.rawValue)
        try FileManager.default.removeItem(atPath: used.directory.rawValue)

        XCTAssertEqual(catalog.prunableWorktrees(of: parent.id), [empty.id], "only an explicit prune drops history")
        _ = try catalog.mutate(RepositoryIntent(mutation: .pruneWorktree(empty.id)))
        _ = try catalog.mutate(RepositoryIntent(mutation: .pruneWorktree(used.id)))
        XCTAssertThrowsError(try catalog.repository(empty.id))
        XCTAssertThrowsError(try catalog.repository(used.id))
        XCTAssertEqual(Set(catalog.deleting()), [empty.id, used.id], "the server discards their sessions before they go")
    }

    func testAWorktreeFolderLeftWithoutItsGitFileIsGoneAndAPresentOneIsKept() throws {
        let catalog = try open()
        let parent = RepositoryDescriptor.new(directory: try folder("repo"))
        _ = try catalog.mutate(RepositoryIntent(mutation: .create(parent)))
        func worktree(_ name: String) throws -> RepositoryDescriptor {
            let repository = RepositoryDescriptor(directory: try folder(name), name: name, kind: .worktree, parentId: parent.id)
            FileManager.default.createFile(atPath: repository.directory.rawValue + "/.git", contents: Data("gitdir: x\n".utf8))
            try catalog.addWorktree(repository)
            return repository
        }
        let emptied = try worktree("emptied")
        let present = try worktree("present")
        try FileManager.default.removeItem(atPath: emptied.directory.rawValue + "/.git")

        XCTAssertTrue(Catalog.isGone(emptied))
        XCTAssertFalse(Catalog.isGone(present))
        _ = try catalog.mutate(RepositoryIntent(mutation: .pruneWorktree(emptied.id)))
        XCTAssertThrowsError(try catalog.repository(emptied.id))
        XCTAssertThrowsError(try catalog.mutate(RepositoryIntent(mutation: .pruneWorktree(present.id))))
        XCTAssertNoThrow(try catalog.repository(present.id))
        XCTAssertNoThrow(try catalog.mutate(RepositoryIntent(mutation: .pruneWorktree(emptied.id))), "forgetting twice is done")
    }

    func testAnInaccessibleWorktreeIsNotMistakenForADeletedOne() throws {
        let catalog = try open()
        let parent = RepositoryDescriptor.new(directory: try folder("repo"))
        _ = try catalog.mutate(RepositoryIntent(mutation: .create(parent)))
        let directory = try folder("restricted/tree")
        let repository = RepositoryDescriptor(directory: directory, name: "tree", kind: .worktree, parentId: parent.id)
        try catalog.addWorktree(repository)
        let restricted = root.appendingPathComponent("restricted").path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restricted)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted) }
        XCTAssertTrue(catalog.prunableWorktrees(of: parent.id).isEmpty)
        XCTAssertThrowsError(try catalog.mutate(RepositoryIntent(mutation: .pruneWorktree(repository.id))))
        XCTAssertNoThrow(try catalog.repository(repository.id))
    }

    func testPagesFollowTheRevision() throws {
        let catalog = try open()
        for index in 0..<(Limits.catalogPageSize + 2) {
            _ = try catalog.mutate(RepositoryIntent(mutation: .create(.new(directory: try folder("p\(index)")))))
        }
        let first = try catalog.page(after: nil, revision: nil)
        XCTAssertEqual(first.repositories.count, Limits.catalogPageSize)
        let next = try XCTUnwrap(first.next)
        let second = try catalog.page(after: next, revision: first.revision)
        XCTAssertEqual(first.repositories.count + second.repositories.count, Limits.catalogPageSize + 3)
        _ = try catalog.mutate(RepositoryIntent(mutation: .rename(repository: catalog.homeId, name: "Home")))
        XCTAssertThrowsError(try catalog.page(after: next, revision: first.revision)) { error in
            XCTAssertEqual((error as? ServiceError)?.code, .catalogChanged)
        }
    }

    func testSessionsThatWereLiveBecomeEndedOrUnavailableAfterACrash() throws {
        let catalog = try open()
        let saved = SessionInfo(repository: catalog.homeId, id: SessionId(), directory: ServerPath(root.path))
        let lost = SessionInfo(repository: catalog.homeId, id: SessionId(), directory: ServerPath(root.path))
        try catalog.reserve(OperationId(), saved)
        try catalog.reserve(OperationId(), lost)
        try catalog.setLive(saved.id)

        let reopened = try Catalog(directory: root, homeDirectory: root.path, hasSavedScreen: { $0 == saved.id })
        XCTAssertEqual(reopened.record(saved.id)?.status, .ended)
        XCTAssertEqual(reopened.record(lost.id)?.status, .unavailable)
    }
}
