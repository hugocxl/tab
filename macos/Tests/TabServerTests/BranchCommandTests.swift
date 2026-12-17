import Foundation
import XCTest
@testable import TabServer
import TabProtocol

/// The `open` and `close` commands of `settings.json`, for worktrees and for
/// a repository's default branch, and the default branch it names.
final class BranchCommandTests: XCTestCase {
    /// Writes the repository's file and, unless `trusted` is false, lets its commands run.
    private func repositorySettings(_ repo: GitTestRepo, _ json: String, trusted: Bool = true) throws {
        try repo.write(".config/tab/settings.json", json)
        var root = try repo.catalog.repository(repo.repository)
        root.runsSettingsCommands = trusted ? true : nil
        repo.catalog.add(root)
    }

    func testARepositorysOwnCommandsRunOnlyOnceTrusted() throws {
        let repo = try GitTestRepo(commit: true)
        try userSettings(repo, #"{"worktrees":{"open":["printf user > order"]},"defaultBranch":{"open":["printf user > default"]}}"#)
        try repositorySettings(repo, #"""
            {"worktrees":{"open":["printf project >> order"],"close":["printf project > \"$TAB_REPOSITORY_PATH/removed\""]},
             "defaultBranch":{"open":["printf project > cloned"]}}
            """#, trusted: false)
        guard case .branchSettings(let settings) = try repo.git(.branchSettings) else { return XCTFail("settings") }
        XCTAssertEqual(settings.worktreeCommands.open.map(\.repository), [false])
        XCTAssertTrue(settings.worktreeCommands.close.isEmpty)
        guard case .worktreeHooks(let hooks) = try repo.git(.worktreeHooks(teardown: false)) else { return XCTFail("hooks") }
        XCTAssertEqual(hooks.map(\.repository), [false])

        // Adding it runs only the user's default-branch commands.
        repo.service.runDefaultBranchCommands(try repo.catalog.repository(repo.repository), closing: false)
        try waitUntil { repo.exists("default") }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(repo.exists("cloned"))

        // Commands a client sends back as the repository's don't run either.
        let sent = [WorktreeHook(command: "printf sent > sent", repository: true)]
        guard case .repository(let worktree) = try repo.git(createAction(repo, runCommands: nil, hooks: sent)) else {
            return XCTFail("worktree")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.directory.rawValue + "/sent"))
        XCTAssertEqual(try repo.git(try removeAction(repo, worktree.id), repository: worktree.id), .done)
        XCTAssertFalse(repo.exists("removed"))

        try repositorySettings(repo, #"{"worktrees":{"open":["printf project >> order"]}}"#)
        guard case .repository(let trusted) = try repo.git(createAction(repo, branch: "trusted")) else { return XCTFail("trusted") }
        XCTAssertEqual(try String(contentsOfFile: trusted.directory.rawValue + "/order", encoding: .utf8), "userproject")
    }

    private func userSettings(_ repo: GitTestRepo, _ json: String) throws {
        try repo.write("user-settings.json", json)
    }

    private func createAction(_ repo: GitTestRepo, runCommands: Bool? = true, hooks: [WorktreeHook]? = nil,
                              branch: String = "feature") -> GitAction {
        .worktree(WorktreeIntent(action: .create(repository: RepositoryId(),
                                                 directory: ServerPath(repo.path + "/nested/trees/" + branch),
                                                 branch: branch, base: "main"),
                                 options: WorktreeOptions(name: "Friendly name", hooks: hooks, runCommands: runCommands)))
    }

    private func removeAction(_ repo: GitTestRepo, _ repository: RepositoryId, runCommands: Bool? = true) throws -> GitAction {
        guard case .removal(let expected) = try repo.git(.inspectRemoval, repository: repository) else {
            throw GitTestError.failed("removal")
        }
        return .worktree(WorktreeIntent(action: .remove(expected: expected), options: WorktreeOptions(runCommands: runCommands)))
    }

    func testWorktreeCommandsMergeBothFilesRunInOrderWithTheirVariablesAndOnce() throws {
        let repo = try GitTestRepo(commit: true)
        try userSettings(repo, #"{"worktrees":{"open":["printf user > order"],"close":[{"name":"User","command":"printf user >> \"$TAB_REPOSITORY_PATH/removed\""}]}}"#)
        try repositorySettings(repo, #"""
            {"worktrees":{"open":["printf project >> order",
              "printf '%s\\n' \"$TAB_REPOSITORY_PATH\" \"$TAB_BRANCH_PATH\" \"$TAB_BRANCH\" \"$TAB_WORKTREE_NAME\" \"$TAB_WORKTREE_ID\" > environment"],
             "close":["printf project > \"$TAB_REPOSITORY_PATH/removed\""]}}
            """#)
        guard case .branchSettings(let settings) = try repo.git(.branchSettings) else { return XCTFail("settings") }
        XCTAssertEqual(settings.worktreeCommands.open.map(\.repository), [false, true, true])
        XCTAssertEqual(settings.worktreeCommands.close.map(\.repository), [true, false])
        XCTAssertEqual(settings.worktreeCommands.close.last?.name, "User")

        let action = createAction(repo)
        guard case .repository(let repository) = try repo.git(action) else { return XCTFail("project") }
        XCTAssertEqual(repository.name, "Friendly name")
        let target = repository.directory.rawValue
        XCTAssertEqual(try String(contentsOfFile: target + "/order", encoding: .utf8), "userproject")
        let values = try String(contentsOfFile: target + "/environment", encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(values.map(String.init), [repo.path, target, "feature", "Friendly name", repository.id.description])
        // A retry gets the first answer without running anything again.
        XCTAssertEqual(try repo.git(action), .repository(repository))
        XCTAssertEqual(try String(contentsOfFile: target + "/order", encoding: .utf8), "userproject")

        let removal = try removeAction(repo, repository.id)
        XCTAssertEqual(try repo.git(removal, repository: repository.id), .done)
        XCTAssertEqual(try repo.git(removal, repository: repository.id), .done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target))
        XCTAssertEqual(try repo.read("removed"), "projectuser")
    }

    func testCommandsRunOnlyWhenAskedAndABrokenFileStopsOnlyThoseThatAsk() throws {
        let repo = try GitTestRepo(commit: true)
        try repositorySettings(repo, #"{"worktrees":{"open":["touch open-ran"],"close":["touch \"$TAB_REPOSITORY_PATH/close-ran\""]}}"#)
        guard case .repository(let quiet) = try repo.git(createAction(repo, runCommands: nil)) else { return XCTFail("project") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: quiet.directory.rawValue + "/open-ran"))
        XCTAssertEqual(try repo.git(try removeAction(repo, quiet.id, runCommands: nil), repository: quiet.id), .done)
        XCTAssertFalse(repo.exists("close-ran"))

        try repositorySettings(repo, #"{"worktrees":{"location":"../fixed"}}"#)
        XCTAssertTrue(repo.errorMessage { try repo.git(self.createAction(repo, branch: "broken")) }.contains("{branch}"))
        XCTAssertFalse(repo.exists("nested/trees/broken"))
        guard case .repository(let repository) = try repo.git(createAction(repo, runCommands: nil, branch: "other")) else {
            return XCTFail("project")
        }
        XCTAssertEqual(try repo.git(try removeAction(repo, repository.id, runCommands: nil), repository: repository.id), .done)
    }

    func testOpenFailureKeepsTheWorktreeAndReportsItOnReplay() throws {
        let repo = try GitTestRepo(commit: true)
        try repositorySettings(repo, #"{"worktrees":{"open":["printf once >> attempted; echo open-failure >&2; exit 1","touch should-not-run"]}}"#)
        let action = createAction(repo)
        let reply = try repo.git(action)
        guard case .worktreeSetupFailed(let repository, let message) = reply else { return XCTFail("open failure") }
        XCTAssertTrue(message.contains("open-failure"), message)
        XCTAssertEqual(try repo.catalog.repository(repository.id), repository)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repository.directory.rawValue + "/.git"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repository.directory.rawValue + "/should-not-run"))
        XCTAssertEqual(try repo.git(action), reply)
        XCTAssertEqual(try String(contentsOfFile: repository.directory.rawValue + "/attempted", encoding: .utf8), "once")
    }

    func testCloseFailureStillRemovesTheWorktreeAndSaysWhatFailed() throws {
        let repo = try GitTestRepo(commit: true)
        guard case .repository(let repository) = try repo.git(createAction(repo)) else { return XCTFail("project") }
        let target = repository.directory.rawValue
        try repositorySettings(repo, #"{"worktrees":{"close":["echo close-failure >&2; exit 1"]}}"#)
        guard case .commandsFailed(let message) = try repo.git(try removeAction(repo, repository.id), repository: repository.id) else {
            return XCTFail("close failure")
        }
        XCTAssertTrue(message.contains("close-failure"), message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target))
        XCTAssertFalse(repo.catalog.contains(repository.id))
    }

    func testOlderClientsSeeTheCommandsAsHooksAndStillRunWhatTheySend() throws {
        let repo = try GitTestRepo(commit: true)
        try repositorySettings(repo, #"{"worktrees":{"open":[{"name":"Mark","command":"touch open-ran"}],"close":["true"]}}"#)
        guard case .worktreeHooks(let hooks) = try repo.git(.worktreeHooks(teardown: false)) else { return XCTFail("hooks") }
        XCTAssertEqual(hooks, [WorktreeHook(command: "touch open-ran", name: "Mark", repository: true)])
        guard case .repository(let repository) = try repo.git(createAction(repo, runCommands: nil, hooks: hooks)) else {
            return XCTFail("project")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: repository.directory.rawValue + "/open-ran"))
    }

    func testVariablesKeepTheRepositoryPathAndCanonicalizeTheWorktreePath() throws {
        let repo = try GitTestRepo(commit: true)
        let alias = repo.path + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: repo.path)
        repo.catalog.add(RepositoryDescriptor(id: repo.repository, directory: ServerPath(alias), name: "Alias"))
        try repositorySettings(repo, #"{"worktrees":{"open":["printf '%s\\n' \"$TAB_REPOSITORY_PATH\" \"$TAB_BRANCH_PATH\" \"$PWD\" > environment"]}}"#)
        let target = alias + "/tree"
        guard case .repository(let repository) = try repo.git(.worktree(WorktreeIntent(action: .create(
            repository: RepositoryId(), directory: ServerPath(target), branch: "feature", base: "main"),
            options: WorktreeOptions(runCommands: true)))) else {
            return XCTFail("project")
        }
        let canonicalTarget = repo.path + "/tree"
        XCTAssertEqual(repository.directory.rawValue, canonicalTarget)
        let values = try String(contentsOfFile: canonicalTarget + "/environment", encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(values, [alias, canonicalTarget, canonicalTarget])
    }

    func testTheNamedDefaultBranchWinsOverDetectionForBranchesAndStatus() throws {
        let repo = try GitTestRepo(commit: true)
        _ = try repo.run("branch", "develop")
        guard case .branches(let detected) = try repo.git(.branches) else { return XCTFail("branches") }
        XCTAssertEqual(detected.filter(\.isDefault).map(\.name), ["main"])
        try userSettings(repo, #"{"defaultBranch":{"name":"main"}}"#)
        try repositorySettings(repo, #"{"defaultBranch":{"name":"develop"}}"#)
        guard case .branches(let branches) = try repo.git(.branches) else { return XCTFail("branches") }
        XCTAssertEqual(branches.filter(\.isDefault).map(\.name), ["develop"])
        guard case .status(let status) = try repo.git(.status(local: true)) else { return XCTFail("status") }
        XCTAssertEqual(status.defaultBranch, "develop")
        // A broken file never breaks Git.
        try repositorySettings(repo, "{")
        guard case .branches(let fallback) = try repo.git(.branches) else { return XCTFail("branches") }
        XCTAssertEqual(fallback.filter(\.isDefault).map(\.name), ["main"])
        XCTAssertTrue(repo.errorMessage { try repo.git(.branchSettings) }.contains(".config/tab/settings.json"))
    }

    func testDefaultBranchCommandsRunInTheBackgroundAndReportFailures() throws {
        let repo = try GitTestRepo(commit: true)
        try repositorySettings(repo, #"""
            {"defaultBranch":{"open":["printf '%s %s' \"$TAB_BRANCH\" \"$TAB_BRANCH_PATH\" > opened"],
             "close":["echo close-failure >&2; exit 1"]}}
            """#)
        let repository = try repo.catalog.repository(repo.repository)
        repo.service.runDefaultBranchCommands(repository, closing: false)
        try waitUntil { repo.exists("opened") }
        XCTAssertEqual(try repo.read("opened"), "main \(repo.path)")
        repo.service.runDefaultBranchCommands(repository, closing: true)
        try waitUntil { !repo.events.broadcasts.isEmpty }
        guard case .branchCommandsFailed(let id, let message) = repo.events.broadcasts.first else { return XCTFail("event") }
        XCTAssertEqual(id, repository.id)
        XCTAssertTrue(message.contains("close-failure"), message)
        // Worktrees and Home never run default-branch commands.
        var worktree = repository
        worktree.kind = .worktree
        worktree.parentId = RepositoryId()
        repo.service.runDefaultBranchCommands(worktree, closing: true)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(repo.events.broadcasts.count, 1)
    }

    func testCommandsShareOneTimeLimit() throws {
        XCTAssertEqual(BranchCommandRunner.limit, 300)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tab-commands-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = BranchCommandRunner(userFile: directory.appendingPathComponent("none.json"))
        let started = Date()
        XCTAssertThrowsError(try runner.run([BranchCommand(command: "sleep 0.3", repository: true),
                                             BranchCommand(command: "sleep 10", repository: true)],
                                            in: directory.path, variables: [:], limit: 0.6)) {
            XCTAssertTrue(($0 as? ServiceError)?.message.contains("timed out") == true, "\($0)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw GitTestError.failed("timed out waiting") }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }
}
