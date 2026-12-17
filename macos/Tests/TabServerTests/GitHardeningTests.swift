import Darwin
import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

/// What a repository's own files, or a client, may not make the server do:
/// run commands it didn't approve, run programs a cloned `.git/config` names,
/// or follow links out of the repository.
final class GitHardeningTests: XCTestCase {
    private func repositorySettings(_ repo: GitTestRepo, _ json: String, trusted: Bool) throws {
        try repo.write(".config/tab/settings.json", json)
        var root = try repo.catalog.repository(repo.repository)
        root.runsSettingsCommands = trusted ? true : nil
        repo.catalog.add(root)
    }

    private func create(_ repo: GitTestRepo, branch: String, hooks: [WorktreeHook]?) throws -> RepositoryDescriptor {
        let action = GitAction.worktree(WorktreeIntent(
            action: .create(repository: RepositoryId(), directory: ServerPath(repo.path + "/trees/" + branch),
                            branch: branch, base: "main"),
            options: WorktreeOptions(hooks: hooks, runCommands: nil)))
        guard case .repository(let worktree) = try repo.git(action) else { throw GitTestError.failed("worktree") }
        return worktree
    }

    // MARK: Worktree commands

    func testClientHooksRunOnlyCommandsTheServerReadAndTrusts() throws {
        let repo = try GitTestRepo(commit: true)
        try repo.write("user-settings.json", #"{"worktrees":{"open":[{"name":"User","command":"touch user-ran"}]}}"#)
        try repositorySettings(repo, #"{"worktrees":{"open":["touch repository-ran"]}}"#, trusted: false)

        // An arbitrary command, and the repository's own command with its flag spoofed.
        let sent = [WorktreeHook(command: "touch arbitrary-ran", repository: false),
                    WorktreeHook(command: "touch repository-ran", repository: false)]
        let first = try create(repo, branch: "first", hooks: sent)
        for file in ["arbitrary-ran", "repository-ran", "user-ran"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: first.directory.rawValue + "/" + file), file)
        }

        // The user's command runs when named, under its own name only.
        XCTAssertFalse(FileManager.default.fileExists(atPath: try create(repo, branch: "renamed", hooks: [
            WorktreeHook(command: "touch user-ran", name: "Other", repository: false),
        ]).directory.rawValue + "/user-ran"))
        let named = try create(repo, branch: "named", hooks: [
            WorktreeHook(command: "touch user-ran", name: "User", repository: true),
            WorktreeHook(command: "touch arbitrary-ran", repository: false),
        ])
        XCTAssertTrue(FileManager.default.fileExists(atPath: named.directory.rawValue + "/user-ran"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: named.directory.rawValue + "/arbitrary-ran"))

        // Once trusted, the repository's command may be named too, but still nothing else.
        try repositorySettings(repo, #"{"worktrees":{"open":["touch repository-ran"]}}"#, trusted: true)
        let trusted = try create(repo, branch: "trusted", hooks: sent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: trusted.directory.rawValue + "/repository-ran"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: trusted.directory.rawValue + "/arbitrary-ran"))
    }

    func testAllowedHooksTakeTheServersCommandAndFlag() {
        let runnable = [BranchCommand(command: "make", name: nil, repository: true),
                        BranchCommand(command: "npm ci", name: "Install", repository: false)]
        let allowed = GitService.allowed([WorktreeHook(command: "npm ci", name: "Install", repository: true),
                                          WorktreeHook(command: "make", repository: false),
                                          WorktreeHook(command: "rm -rf ~", repository: false)], among: runnable)
        XCTAssertEqual(allowed, runnable)
        XCTAssertEqual(GitService.allowed([WorktreeHook(command: "npm ci", repository: false)], among: runnable), [])
    }

    // MARK: Worktree location and clones

    func testUntrustedRepositoryChoosesNeitherWorktreeLocationNorClones() throws {
        let repo = try GitTestRepo(commit: true)
        try repo.write("secret", "token")
        try repo.write(".gitignore", "secret\n")
        try repositorySettings(repo, #"{"worktrees":{"location":"/tmp/elsewhere/{branch}","clone":["secret"]}}"#, trusted: false)
        guard case .branchSettings(let untrusted) = try repo.git(.branchSettings) else { return XCTFail("settings") }
        XCTAssertNil(untrusted.worktreeLocation)
        XCTAssertEqual(untrusted.worktreeClones, [])
        let worktree = try create(repo, branch: "plain", hooks: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.directory.rawValue + "/secret"))

        try repo.write("user-settings.json", #"{"worktrees":{"location":"~/mine/{branch}"}}"#)
        guard case .branchSettings(let user) = try repo.git(.branchSettings) else { return XCTFail("settings") }
        XCTAssertEqual(user.worktreeLocation, "~/mine/{branch}", "the user's own location still applies")

        try repo.write("user-settings.json", "{}")
        try repositorySettings(repo, #"{"worktrees":{"location":"/tmp/elsewhere/{branch}","clone":["secret"]}}"#, trusted: true)
        guard case .branchSettings(let trusted) = try repo.git(.branchSettings) else { return XCTFail("settings") }
        XCTAssertEqual(trusted.worktreeLocation, "/tmp/elsewhere/{branch}")
        XCTAssertEqual(trusted.worktreeClones, ["secret"])
    }

    func testClonePathsNeverReachIntoGit() {
        for bad in [".git", ".git/hooks", "a/.git/config", ".GIT/hooks", "./.Git"] {
            XCTAssertNil(TabConfig.clonePath(bad), bad)
        }
        XCTAssertEqual(TabConfig.clonePath(".github/workflows"), ".github/workflows")
        XCTAssertThrowsError(try TabConfig.parse(Data(#"{"worktrees":{"clone":[".git/hooks"]}}"#.utf8), repository: true))
    }

    // MARK: Programs from .git/config

    func testGitNeverRunsTheRepositorysFsmonitor() throws {
        let repo = try GitTestRepo(commit: true)
        let marker = repo.path + "/fsmonitor-ran"
        let hook = repo.path + "/.git/fsmonitor-hook"
        try Data("#!/bin/sh\ntouch '\(marker)'\nexit 1\n".utf8).write(to: URL(fileURLWithPath: hook))
        chmod(hook, 0o755)
        try repo.run("config", "core.fsmonitor", hook)
        try repo.write("changed", "x\n")
        _ = try repo.git(.status(local: true))
        _ = try repo.git(.changes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
        XCTAssertTrue(GitCommand.safetyArguments.contains("core.fsmonitor=false"))
        XCTAssertTrue(GitCommand.safetyArguments.contains("protocol.ext.allow=never"))
    }

    func testLaneDiffsRunNoExternalDiffOrTextconv() throws {
        let repo = try GitTestRepo(commit: true)
        let marker = repo.path + "/driver-ran"
        let driver = repo.path + "/.git/driver"
        try Data("#!/bin/sh\ntouch '\(marker)'\ncat \"$1\" 2>/dev/null\n".utf8).write(to: URL(fileURLWithPath: driver))
        chmod(driver, 0o755)
        try repo.write("file.txt", "one\n")
        try repo.write(".gitattributes", "*.txt diff=conv\n")
        try repo.commit("base")
        try repo.run("config", "diff.external", driver)
        try repo.run("config", "diff.conv.textconv", driver)
        try repo.run("switch", "-c", "feature")
        try repo.write("file.txt", "two\n")
        try repo.commit("change")
        try repo.write("file.txt", "three\n")
        let lane = ProjectLane(repository: repo.repository, worktree: repo.repository, name: "lane", directory: repo.path,
                               branch: "feature", base: "main", owned: false)
        let diff = ProjectLaneGit(git: GitCommand()).diff(lane, maxBytes: 1 << 20)
        XCTAssertTrue(diff.diff.contains("+two"), diff.diff)
        _ = ProjectLaneGit(git: GitCommand()).status(lane)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    func testLanesRefuseBranchesGitWouldReadAsOptions() throws {
        let repo = try GitTestRepo(commit: true)
        let lanes = ProjectLaneGit(git: GitCommand())
        let lane = ProjectLane(repository: repo.repository, worktree: repo.repository, name: "lane", directory: repo.path,
                               branch: "main", base: "--output=\(repo.path)/written", owned: false)
        XCTAssertEqual(lanes.merge([lane]).map(\.result), [.blocked])
        XCTAssertEqual(lanes.status(lane).ahead, 0)
        lanes.deleteBranchIfMerged("--force", base: "main", in: repo.path)
        XCTAssertFalse(repo.exists("written"))
        XCTAssertFalse(ProjectLaneGit.isSafeBranch("-x"))
        XCTAssertEqual(ProjectLaneGit.ref("main"), "refs/heads/main")
    }

    // MARK: Links

    func testDiscardNeverDeletesThroughALinkedFolder() throws {
        let repo = try GitTestRepo(commit: true)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("tab-out-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try "keep".write(toFile: outside + "/victim", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: repo.path + "/linked", withDestinationPath: outside)

        XCTAssertThrowsError(try NoFollowFiles.unlinkFile("linked/victim", in: repo.path))
        XCTAssertThrowsError(try NoFollowFiles.info("linked/victim", in: repo.path))
        XCTAssertNil(NoFollowFiles.read("linked/victim", in: repo.path, limit: 100, whole: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside + "/victim"))

        // The file a link names isn't read either, and a FIFO doesn't hold the read.
        try FileManager.default.createSymbolicLink(atPath: repo.path + "/leaf", withDestinationPath: outside + "/victim")
        XCTAssertNil(NoFollowFiles.read("leaf", in: repo.path, limit: 100, whole: true))
        XCTAssertNil(GitRepository.untrackedLines(ServerPath("leaf"), in: repo.path))
        XCTAssertEqual(mkfifo(repo.path + "/pipe", 0o600), 0)
        XCTAssertNil(NoFollowFiles.read("pipe", in: repo.path, limit: 100, whole: true))
        try repo.write("plain", "a\nb")
        XCTAssertEqual(GitRepository.untrackedLines(ServerPath("plain"), in: repo.path), 2)

        // Discarding the link removes only the link.
        try FileManager.default.removeItem(atPath: repo.path + "/pipe")
        _ = try repo.git(.discard([ServerPath("leaf")]))
        XCTAssertFalse(repo.exists("leaf"))
        XCTAssertEqual(try String(contentsOfFile: outside + "/victim", encoding: .utf8), "keep")
    }

    func testMovingContentsAsideRefusesAReplacedOrLinkedFolder() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tab-aside-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: base) }
        let real = base + "/real", link = base + "/link"
        try FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
        try "data".write(toFile: real + "/file", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)

        XCTAssertThrowsError(try GitService.moveContentsAside(link))
        let identity = try XCTUnwrap(GitService.identity(real))
        let other = GitService.FileIdentity(device: identity.device, inode: identity.inode &+ 1)
        XCTAssertThrowsError(try GitService.moveContentsAside(real, expected: other))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: real), ["file"])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: base).contains { $0.contains("tab-removing") })

        let discarded = try GitService.moveContentsAside(real, expected: identity)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: real), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: discarded), ["file"])
    }
}
