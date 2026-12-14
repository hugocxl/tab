import TabProtocol
import XCTest
@testable import TabMobileKit

final class SourceControlTests: XCTestCase {
    private func status(_ path: String, _ index: GitStatusCode, _ worktree: GitStatusCode,
                        staged: UInt64? = nil, unstaged: UInt64? = nil) -> GitFileStatus {
        GitFileStatus(file: GitFile(path: ServerPath(path), index: index, worktree: worktree),
                      staged: GitLineStat(additions: staged, deletions: 0),
                      unstaged: GitLineStat(additions: unstaged, deletions: 0))
    }

    /// Files fall in the Mac panel's groups and order: a partly staged file is
    /// in both Staged and Changes with each side's counts, a conflict only in
    /// Conflicts, and rows sort by path within a group.
    func testGroupsChangesAsTheMacPanel() {
        let changes = SourceControlChanges([
            status("b.swift", .modified, .unmodified, staged: 3),
            status("a.swift", .modified, .modified, staged: 1, unstaged: 2),
            status("new.txt", .untracked, .untracked),
            status("both.swift", .unmerged, .unmerged),
            status("gone.swift", .unmodified, .deleted),
        ])
        XCTAssertEqual(changes.sections.map(\.group), [.conflicts, .staged, .changes, .untracked])
        XCTAssertEqual(changes.rows(in: .staged).map(\.path), ["a.swift", "b.swift"])
        XCTAssertEqual(changes.rows(in: .staged).map(\.additions), [1, 3])
        XCTAssertEqual(changes.rows(in: .changes).map(\.path), ["a.swift", "gone.swift"])
        XCTAssertEqual(changes.rows(in: .changes).first?.additions, 2)
        XCTAssertEqual(changes.rows(in: .conflicts).map(\.path), ["both.swift"])
        XCTAssertEqual(changes.rows(in: .untracked).map(\.letter), ["U"])
        XCTAssertEqual(changes.rows(in: .changes).last?.letter, "D")
        XCTAssertEqual(changes.rows(in: .changes).last?.statusName, "Deleted")
        XCTAssertTrue(changes.rows(in: .staged).allSatisfy(\.staged))
    }

    func testEmptyStatusHasNoSections() {
        XCTAssertTrue(SourceControlChanges([]).isEmpty)
        XCTAssertFalse(SourceControlChanges([]).canCommit(message: "Fix", amend: false))
        // Amending needs no changes and no message.
        XCTAssertTrue(SourceControlChanges([]).canCommit(message: "", amend: true))
    }

    /// Commit takes the staged files, or everything when nothing is staged;
    /// conflicts and empty messages block it.
    func testCommitRules() {
        let unstaged = SourceControlChanges([status("a", .unmodified, .modified)])
        XCTAssertTrue(unstaged.commitsAll)
        XCTAssertTrue(unstaged.canCommit(message: "Fix", amend: false))
        XCTAssertFalse(unstaged.canCommit(message: "  \n", amend: false))

        let staged = SourceControlChanges([status("a", .added, .unmodified), status("b", .unmodified, .modified)])
        XCTAssertFalse(staged.commitsAll)

        let conflicted = SourceControlChanges([status("a", .unmerged, .unmerged), status("b", .modified, .unmodified)])
        XCTAssertFalse(conflicted.canCommit(message: "Fix", amend: false))
        XCTAssertFalse(conflicted.canCommit(message: "Fix", amend: true))
    }

    func testBranchLine() {
        XCTAssertEqual(GitBranchLine.describe(GitSummary(branch: "main")), "Not published")
        XCTAssertEqual(GitBranchLine.describe(GitSummary(branch: "main", upstream: "origin/main")), "Up to date")
        XCTAssertEqual(GitBranchLine.describe(GitSummary(branch: "main", upstream: "origin/main", ahead: 2)), "2 to push")
        XCTAssertEqual(GitBranchLine.describe(GitSummary(branch: "main", upstream: "origin/main", ahead: 1, behind: 3)),
                       "1 to push, 3 to pull")
    }

    func testDiscardMessage() {
        XCTAssertTrue(SourceControlChanges.discardMessage(["a.swift"]).hasPrefix("Discard changes to “a.swift”?"))
        XCTAssertTrue(SourceControlChanges.discardMessage(["a", "b"]).hasPrefix("Discard changes to 2 files?"))
    }

    func testHistoryPagesSkipKnownCommitsAndParseDates() {
        let first = GitCommit(hash: "aaa", shortHash: "aaa", subject: "One", authorName: "H", authorDate: "2026-12-01T10:00:00Z")
        let second = GitCommit(hash: "bbb", shortHash: "bbb", subject: "Two", authorName: "H", authorDate: "2026-12-01T09:00:00+01:00",
                               refs: [GitRef(name: "HEAD", kind: .head), GitRef(name: "main", kind: .localBranch)])
        XCTAssertEqual(GitHistory.appending([first, second], to: [first]).map(\.hash), ["aaa", "bbb"])
        XCTAssertEqual(GitHistory.date(first), Date(timeIntervalSince1970: 1_796_119_200))
        XCTAssertEqual(GitHistory.date(second), Date(timeIntervalSince1970: 1_796_112_000))
        XCTAssertEqual(GitHistory.refLabels(second), ["main"])
    }
}
