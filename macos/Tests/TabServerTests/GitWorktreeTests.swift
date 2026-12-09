import Foundation
import XCTest
@testable import TabServer
import TabProtocol

final class GitWorktreeTests: XCTestCase {
    private func create(_ repo: GitTestRepo, directory: String? = nil, branch: String = "feature",
                        base: String? = "main") throws -> (RepositoryId, String, GitAction) {
        let id = RepositoryId()
        let directory = directory ?? repo.path + "/checkout"
        let action = GitAction.worktree(WorktreeIntent(action: .create(repository: id, directory: ServerPath(directory),
                                                                       branch: branch, base: base)))
        _ = try repo.git(action)
        return (id, directory, action)
    }

    private func inspect(_ repo: GitTestRepo, _ repository: RepositoryId) throws -> WorktreeRemoval {
        guard case .removal(let removal) = try repo.git(.inspectRemoval, repository: repository) else {
            throw GitTestError.failed("removal")
        }
        return removal
    }

    func testCreateListInspectAndRemoveWithRetries() throws {
        let repo = try GitTestRepo(commit: true)
        let (id, directory, action) = try create(repo)
        XCTAssertEqual(try repo.git(action), try repo.git(action))
        var isDirectory: ObjCBool = true
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory + "/.git", isDirectory: &isDirectory))
        XCTAssertFalse(isDirectory.boolValue)
        let repository = try repo.catalog.repository(id)
        XCTAssertEqual(repository.kind, .worktree)
        XCTAssertEqual(repository.parentId, repo.repository)
        XCTAssertEqual(repository.name, "feature")
        guard case .worktrees(let entries) = try repo.git(.worktrees) else { return XCTFail("worktrees") }
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries[0].primary)
        XCTAssertTrue(entries.contains { $0.registered == id && $0.branch == "feature" })
        XCTAssertEqual(try repo.git(.summary, repository: id), .summary(try repo.summary(at: directory)))

        let expected = try inspect(repo, id)
        XCTAssertFalse(expected.dirty)
        XCTAssertEqual(expected.branch, "feature")
        let remove = GitAction.worktree(WorktreeIntent(action: .remove(expected: expected)))
        XCTAssertEqual(try repo.git(remove, repository: id), .done)
        XCTAssertEqual(try repo.git(remove, repository: id), .done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
        XCTAssertFalse(repo.catalog.contains(id))
        XCTAssertTrue(repo.exists(".git"))
        XCTAssertEqual(repo.catalog.endedSessions.first?.0, id)
    }

    func testInspectRemovalReportsUncommittedChangesAndStaleConfirmationsKeepFiles() throws {
        let repo = try GitTestRepo(commit: true)
        let (id, directory, _) = try create(repo)
        let clean = try inspect(repo, id)
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: directory + "/new"))
        let dirty = try inspect(repo, id)
        XCTAssertTrue(dirty.dirty)
        XCTAssertFalse(dirty.status.isEmpty)
        let message = repo.errorMessage {
            try repo.git(.worktree(WorktreeIntent(action: .remove(expected: clean))), repository: id)
        }
        XCTAssertTrue(message.contains("inspect and confirm removal again"), message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory + "/new"))
        XCTAssertTrue(repo.errorMessage { try repo.git(.inspectRemoval) }.contains("Only a child worktree"))
    }

    func testCreatingInAnExistingFolderSaysSoAndKeepsIt() throws {
        let repo = try GitTestRepo(commit: true)
        try repo.write("taken/keep", "keep me")
        let message = repo.errorMessage { try self.create(repo, directory: repo.path + "/taken", base: "HEAD") }
        XCTAssertTrue(message.contains("already exists"), message)
        XCTAssertEqual(try repo.read("taken/keep"), "keep me")
    }

    func testFailedCreationRemovesOnlyTheFolderItReserved() throws {
        let repo = try GitTestRepo(commit: true)
        XCTAssertThrowsError(try create(repo, directory: repo.path + "/nested/new", base: "missing-base"))
        XCTAssertFalse(repo.exists("nested/new"))
        XCTAssertThrowsError(try create(repo, directory: repo.path + "/nested/existing", branch: "main", base: nil))
        XCTAssertFalse(repo.exists("nested/existing"))
    }

    func testCreatingFromAnExistingBranchReusesABranchHeldByADeletedWorktree() throws {
        let repo = try GitTestRepo(commit: true)
        let stale = repo.path + "/stale"
        try repo.run("worktree", "add", "-b", "release", stale)
        try FileManager.default.removeItem(atPath: stale)
        _ = try create(repo, directory: repo.path + "/release", branch: "release", base: nil)
        let worktrees = try GitRepository(path: repo.path, git: GitCommand()).worktrees()
        XCTAssertTrue(worktrees.allSatisfy { !$0.prunable })
        XCTAssertTrue(worktrees.contains { $0.branch == "release" && $0.directory.rawValue.hasSuffix("/release") })
    }

    func testFetchedBaseStartsFromTheRemoteWithoutTrackingItAndIsRecorded() throws {
        let repo = try GitTestRepo(commit: true)
        try repo.addRemote()
        try repo.run("commit", "--allow-empty", "-m", "only on the remote")
        try repo.run("push", "origin", "main")
        let remoteHead = try repo.run("rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        try repo.run("reset", "--hard", "HEAD~1")
        try repo.run("update-ref", "-d", "refs/remotes/origin/main")

        let id = RepositoryId()
        let directory = repo.path + "/checkout"
        _ = try repo.git(.worktree(WorktreeIntent(
            action: .create(repository: id, directory: ServerPath(directory), branch: "feature", base: "main"),
            options: WorktreeOptions(fetchBase: true))))

        XCTAssertEqual(try GitTestRepo.git(directory, "rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines), remoteHead)
        XCTAssertEqual(try repo.run("config", "--get", "branch.feature.tabBase").trimmingCharacters(in: .whitespacesAndNewlines),
                       "origin/main")
        XCTAssertThrowsError(try repo.run("config", "--get", "branch.feature.remote"), "the new branch must not push to the base")
        guard case .summary(let fresh?) = try repo.git(.summary, repository: id) else { return XCTFail("summary") }
        XCTAssertEqual(fresh.base, "origin/main")
        XCTAssertEqual(fresh.baseAhead, 0)
        XCTAssertEqual(fresh.baseBehind, 0)
        try GitTestRepo.git(directory, "commit", "--allow-empty", "-m", "work")
        guard case .summary(let ahead?) = try repo.git(.summary, repository: id) else { return XCTFail("summary") }
        XCTAssertEqual(ahead.baseAhead, 1)
    }

    func testFetchedBaseFallsBackToTheLocalBranchWithoutARemote() throws {
        let repo = try GitTestRepo(commit: true)
        let id = RepositoryId()
        _ = try repo.git(.worktree(WorktreeIntent(
            action: .create(repository: id, directory: ServerPath(repo.path + "/checkout"), branch: "feature", base: "main"),
            options: WorktreeOptions(fetchBase: true))))
        XCTAssertEqual(try repo.run("config", "--get", "branch.feature.tabBase").trimmingCharacters(in: .whitespacesAndNewlines), "main")
    }

    func testAFailedFetchStartsFromTheLocalBranchNotAStaleRemoteCopy() throws {
        let repo = try GitTestRepo(commit: true)
        try repo.addRemote()
        let stale = try repo.run("rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        try repo.run("commit", "--allow-empty", "-m", "local only")
        // The remote never had main, but an old remote-tracking ref remains.
        try repo.run("update-ref", "refs/remotes/origin/main", stale)
        let directory = repo.path + "/checkout"
        _ = try repo.git(.worktree(WorktreeIntent(
            action: .create(repository: RepositoryId(), directory: ServerPath(directory), branch: "feature", base: "main"),
            options: WorktreeOptions(fetchBase: true))))
        XCTAssertEqual(try GitTestRepo.git(directory, "rev-parse", "HEAD"), try repo.run("rev-parse", "main"))
        XCTAssertEqual(try repo.run("config", "--get", "branch.feature.tabBase").trimmingCharacters(in: .whitespacesAndNewlines), "main")
    }

    func testRemovalInspectionListsIgnoredPathsAndNewOnesDontBlockRemoval() throws {
        let repo = try GitTestRepo(commit: true)
        try repo.write(".gitignore", ".env\n*.log\nnode_modules/\n")
        try repo.commit("ignore")
        let (id, directory, _) = try create(repo)
        try Data("SECRET=1".utf8).write(to: URL(fileURLWithPath: directory + "/.env"))
        try FileManager.default.createDirectory(atPath: directory + "/node_modules/pkg", withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: directory + "/node_modules/pkg/index.js"))
        let expected = try inspect(repo, id)
        XCTAssertFalse(expected.dirty)
        XCTAssertEqual(Set(expected.ignoredPaths ?? []), [".env", "node_modules/"])

        try Data("written by a dev server".utf8).write(to: URL(fileURLWithPath: directory + "/server.log"))
        XCTAssertEqual(try repo.git(.worktree(WorktreeIntent(action: .remove(expected: expected))), repository: id), .done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
    }

    func testRemovalDeletesTheSetAsideFilesAfterGitForgetsTheWorktree() throws {
        let repo = try GitTestRepo(commit: true)
        try repo.write(".gitignore", ".build/\n")
        try repo.commit("ignore")
        let (id, directory, _) = try create(repo)
        try FileManager.default.createDirectory(atPath: directory + "/.build/debug", withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: directory + "/.build/debug/product"))
        let expected = try inspect(repo, id)
        XCTAssertEqual(try repo.git(.worktree(WorktreeIntent(action: .remove(expected: expected))), repository: id), .done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
        guard case .worktrees(let entries) = try repo.git(.worktrees) else { return XCTFail("worktrees") }
        XCTAssertEqual(entries.count, 1)
        let parent = (directory as NSString).deletingLastPathComponent
        let deadline = Date().addingTimeInterval(10)
        while try FileManager.default.contentsOfDirectory(atPath: parent).contains(where: { $0.contains(".tab-removing-") }),
              Date() < deadline {
            usleep(20_000)
        }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: parent).contains { $0.contains(".tab-removing-") })
    }

    func testFilesSetAsideForAFailedRemovalGoBack() throws {
        let repo = try GitTestRepo(commit: true)
        let (id, directory, _) = try create(repo)
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: directory + "/notes"))
        let before = try FileManager.default.contentsOfDirectory(atPath: directory).sorted()
        let discarded = try GitService.moveContentsAside(directory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory), [".git"])
        GitService.restoreContents(from: discarded, to: directory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory).sorted(), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: discarded))
        XCTAssertTrue(try inspect(repo, id).dirty)
    }

    func testFailedRegistrationRemovesTheWorktreeAndTheBranchItMade() throws {
        let repo = try GitTestRepo(commit: true)
        try repo.run("branch", "existing")
        repo.catalog.failsAddingWorktrees = true
        XCTAssertThrowsError(try create(repo))
        XCTAssertFalse(repo.exists("checkout"))
        XCTAssertThrowsError(try repo.run("rev-parse", "--verify", "refs/heads/feature"))
        XCTAssertThrowsError(try create(repo, branch: "existing", base: nil))
        XCTAssertNoThrow(try repo.run("rev-parse", "--verify", "refs/heads/existing"), "a branch the user had stays")
    }

    func testCheckoutHookFailureStillRegistersTheCreatedWorktree() throws {
        let repo = try GitTestRepo(commit: true)
        try makeExecutable(repo.path + "/.git/hooks/post-checkout", "#!/bin/sh\nexit 1\n")
        let (id, directory, action) = try create(repo)
        XCTAssertTrue(repo.catalog.contains(id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory + "/.git"))
        guard case .repository = try repo.git(action) else { return XCTFail("project") }
    }

    func testRegisterAddsAnExistingWorktreeAndRefusesThePrimary() throws {
        let repo = try GitTestRepo(commit: true)
        let outside = repo.path + "/outside-tab"
        try repo.run("worktree", "add", "-b", "made-outside", outside)
        guard case .worktrees(let listed) = try repo.git(.worktrees) else { return XCTFail("worktrees") }
        let discovered = try XCTUnwrap(listed.first { $0.directory.rawValue == outside })
        XCTAssertEqual(discovered.branch, "made-outside")
        XCTAssertNil(discovered.registered)
        XCTAssertFalse(discovered.primary || discovered.bare || discovered.prunable)
        let id = RepositoryId()
        guard case .repository(let repository) = try repo.git(.worktree(WorktreeIntent(action: .register(
            repository: id, directory: discovered.directory)))) else { return XCTFail("project") }
        XCTAssertEqual(repository.name, "made-outside")
        XCTAssertEqual(repository.kind, .worktree)
        XCTAssertTrue(repo.catalog.contains(id))
        guard case .worktrees(let imported) = try repo.git(.worktrees) else { return XCTFail("worktrees") }
        XCTAssertEqual(imported.first { $0.directory == discovered.directory }?.registered, id)
        XCTAssertTrue(repo.errorMessage {
            try repo.git(.worktree(WorktreeIntent(action: .register(repository: RepositoryId(), directory: ServerPath(outside)))))
        }.contains("already registered"))
        XCTAssertTrue(repo.errorMessage {
            try repo.git(.worktree(WorktreeIntent(action: .register(repository: RepositoryId(), directory: ServerPath(repo.path)))))
        }.contains("already the parent repository"))
        XCTAssertThrowsError(try repo.git(.worktree(WorktreeIntent(action: .register(
            repository: RepositoryId(), directory: ServerPath(repo.path + "/missing"))))))
    }

    func testRemovalStopsProcessesStillRunningInTheWorktree() throws {
        let repo = try GitTestRepo(commit: true)
        let (id, directory, _) = try create(repo)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let expected = try inspect(repo, id)
        XCTAssertEqual(try repo.git(.worktree(WorktreeIntent(action: .remove(expected: expected))), repository: id), .done)
        process.waitUntilExit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
    }

    func testOperationIdsCannotBeReusedForADifferentRequest() throws {
        let repo = try GitTestRepo(commit: true)
        let operation = OperationId()
        _ = try repo.git(.worktree(WorktreeIntent(operation: operation, action: .create(
            repository: RepositoryId(), directory: ServerPath(repo.path + "/one"), branch: "one", base: "main"))))
        let message = repo.errorMessage {
            try repo.git(.worktree(WorktreeIntent(operation: operation, action: .create(
                repository: RepositoryId(), directory: ServerPath(repo.path + "/two"), branch: "two", base: "main"))))
        }
        XCTAssertTrue(message.contains("reused"), message)
    }

    func testActiveOperationsBlockCatalogChangesAndSessionsInRemovedFolders() throws {
        let operations = WorktreeOperations()
        let repository = RepositoryId()
        try operations.reserve([repository], removal: "/tmp/tree") {
            XCTAssertThrowsError(try operations.checkMutation(of: [repository]))
            XCTAssertThrowsError(try operations.reserve([repository], removal: nil) {})
            XCTAssertThrowsError(try operations.checkSession(directory: "/tmp/tree/sub"))
            XCTAssertNoThrow(try operations.checkSession(directory: "/tmp/treehouse"))
        }
        XCTAssertNoThrow(try operations.checkMutation(of: [repository]))
    }

    func testRepositoryReadsOverlapAndMutationsWaitForReaders() throws {
        let repo = try GitTestRepo(commit: true)
        let lock = try repo.service.lock(forRepository: repo.path)
        let readDone = expectation(description: "read")
        let writeDone = expectation(description: "write")
        let wrote = NSLock()
        var finishedWrite = false
        lock.reading { () -> Void in
            DispatchQueue.global().async {
                do { _ = try repo.git(.summary) } catch { XCTFail("\(error)") }
                readDone.fulfill()
            }
            wait(for: [readDone], timeout: 5)
            DispatchQueue.global().async {
                do { _ = try repo.git(.createBranch("parallel")) } catch { XCTFail("\(error)") }
                wrote.lock()
                finishedWrite = true
                wrote.unlock()
                writeDone.fulfill()
            }
            Thread.sleep(forTimeInterval: 0.2)
            wrote.lock()
            XCTAssertFalse(finishedWrite)
            wrote.unlock()
        }
        wait(for: [writeDone], timeout: 5)
    }
}

extension GitTestRepo {
    func summary(at directory: String) throws -> GitSummary {
        try GitRepository(path: directory, git: GitCommand()).summary()
    }
}
