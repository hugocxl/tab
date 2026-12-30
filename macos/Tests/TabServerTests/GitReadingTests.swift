import Foundation
import XCTest
@testable import TabServer

/// What Tab reads from a repository's files itself must agree with Git, or be left to Git.
final class GitReadingTests: XCTestCase {
    private let git = GitCommand()

    // MARK: Branches

    func testBranchesAreReadLooseOrPackedInARepositoryAndItsWorktrees() throws {
        let repository = try repository()
        try GitTestRepo.git(repository, "branch", "feature/one")
        try GitTestRepo.git(repository, "worktree", "add", "-q", repository + "-lane", "feature/one")
        try GitTestRepo.git(repository, "pack-refs", "--all")
        try GitTestRepo.git(repository, "commit", "-q", "--allow-empty", "-m", "After packing")
        let (refs, lane) = (try XCTUnwrap(GitRefs(repository)), try XCTUnwrap(GitRefs(repository + "-lane")))
        for (name, reader) in [("main", refs), ("feature/one", refs), ("main", lane), ("feature/one", lane)] {
            XCTAssertEqual(reader.tip(name), try commit(name, in: repository), name)
        }
        XCTAssertEqual(lane.branch, "feature/one")
        XCTAssertTrue(lane.isWorktree(of: refs))
        XCTAssertFalse(refs.isWorktree(of: lane))
        XCTAssertEqual(refs.checkout(of: "feature/one").map(canonical), canonical(repository + "-lane"))
        XCTAssertNil(refs.tip("missing"))
        XCTAssertNil(refs.tip("../HEAD"))
        try GitTestRepo.git(repository, "checkout", "-q", "--detach")
        XCTAssertEqual(refs.head, .detached(try commit("HEAD", in: repository)))
    }

    func testWhatOnlyGitCanReadIsLeftToGit() throws {
        let root = try repository()
        try GitTestRepo.git(root, "config", "core.worktree", root)
        XCTAssertNil(GitRefs(root), "the checkout may be elsewhere")
        try GitTestRepo.git(root, "clone", "-q", "--bare", root, root + "-bare")
        XCTAssertNil(GitRefs(root + "-bare"))
        if (try? GitTestRepo.git(root, "init", "-q", "--ref-format=reftable", root + "-tables")) != nil {
            XCTAssertNil(GitRefs(root + "-tables"))
        }
    }

    func testTheRemoteBranchABaseFollows() throws {
        let repository = try repository()
        for (key, value) in [("branch.main.remote", "fork"), ("branch.main.merge", "refs/heads/trunk"), ("branch.mainline.remote", "no")] {
            try GitTestRepo.git(repository, "config", key, value)
        }
        let refs = try XCTUnwrap(GitRefs(repository))
        XCTAssertEqual(refs.upstream(of: "main")?.remote, "fork")
        XCTAssertEqual(refs.upstream(of: "main")?.branch, "trunk")
        XCTAssertNil(refs.upstream(of: "mainline"))
    }

    // MARK: Clean checkouts

    /// The one that matters: never clean when Git says otherwise.
    func testACheckoutIsOnlyCalledCleanWhenGitFindsNothing() throws {
        let repository = try repository()
        func reset() throws {
            try GitTestRepo.git(repository, "reset", "-q", "--hard")
            try GitTestRepo.git(repository, "clean", "-q", "-fdx")
            try settle(repository)
            XCTAssertTrue(isClean(repository))
        }
        try reset()
        let changes: [(String, () throws -> Void)] = [
            ("edited", { try "other\n".write(toFile: repository + "/a.txt", atomically: false, encoding: .utf8) }),
            ("same size and time", {
                let path = repository + "/a.txt"
                let time = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate]!
                try "A\n".write(toFile: path, atomically: false, encoding: .utf8)
                try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: path)
            }),
            ("deleted", { try FileManager.default.removeItem(atPath: repository + "/dir/sub/c.txt") }),
            ("new", { try "n".write(toFile: repository + "/dir/new.txt", atomically: false, encoding: .utf8) }),
            ("new in place of one", {
                try FileManager.default.moveItem(atPath: repository + "/dir/b.txt", toPath: repository + "/dir/z.txt")
            }),
            ("new folder", {
                try FileManager.default.createDirectory(atPath: repository + "/fresh", withIntermediateDirectories: false)
                try "n".write(toFile: repository + "/fresh/n.txt", atomically: false, encoding: .utf8)
            }),
            ("executable", { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repository + "/a.txt") }),
            ("staged", {
                try "staged\n".write(toFile: repository + "/a.txt", atomically: false, encoding: .utf8)
                try GitTestRepo.git(repository, "add", "a.txt")
            }),
            ("only in the index", { try GitTestRepo.git(repository, "rm", "-q", "--cached", "a.txt") }),
            ("another commit's files", { try GitTestRepo.git(repository, "reset", "-q", "--soft", "HEAD~1") }),
        ]
        for (name, change) in changes {
            let head = try commit("HEAD", in: repository)
            try change()
            XCTAssertNotEqual(try GitTestRepo.git(repository, "status", "--porcelain"), "", name)
            XCTAssertFalse(isClean(repository), name)
            try GitTestRepo.git(repository, "reset", "-q", "--hard", head)
            try reset()
        }
    }

    func testIgnoredFilesCountAsCleanUntilTheRulesChange() throws {
        let repository = try repository()
        try "build/\n*.log\n".write(toFile: repository + "/.gitignore", atomically: false, encoding: .utf8)
        try GitTestRepo.git(repository, "add", "-A")
        try GitTestRepo.git(repository, "commit", "-q", "-m", "Ignore")
        try FileManager.default.createDirectory(atPath: repository + "/build", withIntermediateDirectories: false)
        try "o".write(toFile: repository + "/build/out", atomically: false, encoding: .utf8)
        try settle(repository)
        let cleanliness = GitCleanliness()
        XCTAssertFalse(cleanliness.isClean(repository, git: git), "nothing says yet that it is ignored")
        cleanliness.foundClean(repository, git: git)
        XCTAssertTrue(cleanliness.isClean(repository, git: git))
        XCTAssertFalse(cleanliness.isClean(repository, git: git, strict: true), "removing it would lose the build")
        try "x".write(toFile: repository + "/x.txt", atomically: false, encoding: .utf8)
        XCTAssertFalse(cleanliness.isClean(repository, git: git))
        try FileManager.default.removeItem(atPath: repository + "/x.txt")
        XCTAssertTrue(cleanliness.isClean(repository, git: git))
        try "!build/\n".write(toFile: repository + "/.git/info/exclude", atomically: false, encoding: .utf8)
        XCTAssertFalse(cleanliness.isClean(repository, git: git), "other rules may no longer ignore it")
    }

    // MARK: Copies

    func testAnIndexMovedToACopyIsWhatGitWouldWrite() throws {
        let repository = try repository()
        try settle(repository)
        let copy = repository + "-copy"
        try FileManager.default.copyItem(atPath: repository, toPath: copy)
        let index = try XCTUnwrap(GitIndex(Data(contentsOf: URL(fileURLWithPath: repository + "/.git/index"))))
        let moved = try XCTUnwrap(index.moved(from: repository, to: copy))
        try moved.write(to: URL(fileURLWithPath: copy + "/.git/index"))
        XCTAssertEqual(try GitTestRepo.git(copy, "status", "--porcelain"), "")
        // `diff-files` trusts the index alone and names each file whose times don't match.
        XCTAssertEqual(try GitTestRepo.git(copy, "diff-files", "--name-only"), "")
        try GitTestRepo.git(copy, "fsck", "--no-dangling")

        try "changed\n".write(toFile: repository + "/a.txt", atomically: false, encoding: .utf8)
        XCTAssertNil(index.moved(from: repository, to: copy), "an edited original isn't copied as committed")
    }

    // MARK: Helpers

    private func repository() throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("git-reading-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("repo").path
        try FileManager.default.createDirectory(atPath: path + "/dir/sub", withIntermediateDirectories: true)
        try GitTestRepo.initialize(path)
        for (index, file) in ["a.txt", "dir/b.txt", "dir/sub/c.txt"].enumerated() {
            try "\(index)\n".write(toFile: path + "/" + file, atomically: false, encoding: .utf8)
            try GitTestRepo.git(path, "add", "-A")
            try GitTestRepo.git(path, "commit", "-q", "-m", file)
        }
        return path
    }

    /// Files written in the index's own instant are never trusted; have Git write it once more a moment later.
    private func settle(_ repository: String) throws {
        usleep(20_000)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: repository + "/.git/index")
    }

    private func isClean(_ repository: String) -> Bool { GitCleanliness().isClean(repository, git: git) }

    private func commit(_ name: String, in repository: String) throws -> String {
        try GitTestRepo.git(repository, "rev-parse", name).trimmingCharacters(in: .newlines)
    }
}
