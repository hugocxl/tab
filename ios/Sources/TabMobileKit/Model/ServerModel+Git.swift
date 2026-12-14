import Foundation
import Observation
import TabConnection
import TabProtocol

/// A repository's working tree as the Source Control screen lists it: the
/// changed files in the Mac panel's groups, in its order.
public struct SourceControlChanges: Equatable, Sendable {
    public enum Group: Int, CaseIterable, Sendable {
        case conflicts, staged, changes, untracked

        public var title: String {
            switch self {
            case .conflicts: "Conflicts"
            case .staged: "Staged"
            case .changes: "Changes"
            case .untracked: "Untracked"
            }
        }
    }

    /// One file in one group. A partly staged file is a row in both Staged
    /// and Changes, each with its own side's line counts.
    public struct Row: Hashable, Sendable {
        public var file: GitFile
        public var group: Group
        public var additions: UInt64?
        public var deletions: UInt64?

        public var path: String { file.path.rawValue }
        /// Whether its diff is of the index rather than the working tree.
        public var staged: Bool { group == .staged }

        /// The status letter, as the Mac panel shows it: `U` for conflicts
        /// and untracked files, else the index or worktree code.
        public var letter: Character {
            switch group {
            case .conflicts, .untracked: "U"
            case .staged: file.index.porcelain
            case .changes: file.worktree.porcelain
            }
        }

        /// The letter spelled out, for VoiceOver.
        public var statusName: String {
            switch group {
            case .conflicts: return "Conflicted"
            case .untracked: return "Untracked"
            case .staged, .changes:
                switch staged ? file.index : file.worktree {
                case .added: return "Added"
                case .deleted: return "Deleted"
                case .renamed: return "Renamed"
                case .copied: return "Copied"
                case .typeChanged: return "Type changed"
                default: return "Modified"
                }
            }
        }
    }

    public struct Section: Equatable, Sendable {
        public var group: Group
        public var rows: [Row]
    }

    /// Non-empty groups, in the panel's order.
    public private(set) var sections: [Section]

    public init(_ files: [GitFileStatus]) {
        var groups: [Group: [Row]] = [:]
        for status in files {
            let file = status.file
            if file.isConflicted {
                groups[.conflicts, default: []].append(Row(file: file, group: .conflicts))
            } else if file.isUntracked {
                groups[.untracked, default: []].append(Row(file: file, group: .untracked))
            } else {
                if file.isStaged {
                    groups[.staged, default: []].append(Row(file: file, group: .staged, additions: status.staged.additions,
                                                            deletions: status.staged.deletions))
                }
                if file.isUnstaged {
                    groups[.changes, default: []].append(Row(file: file, group: .changes, additions: status.unstaged.additions,
                                                             deletions: status.unstaged.deletions))
                }
            }
        }
        sections = Group.allCases.compactMap { group in
            guard let rows = groups[group], !rows.isEmpty else { return nil }
            return Section(group: group, rows: rows.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending })
        }
    }

    public var isEmpty: Bool { sections.isEmpty }

    public func rows(in group: Group) -> [Row] { sections.first { $0.group == group }?.rows ?? [] }

    /// Whether Commit can go ahead: no conflicts, and either amending or a
    /// message with something to commit. With nothing staged, Commit stages
    /// every change first, as Commit All does.
    public func canCommit(message: String, amend: Bool) -> Bool {
        guard rows(in: .conflicts).isEmpty else { return false }
        if amend { return true }
        return !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isEmpty
    }

    /// Whether Commit takes every change rather than only the staged ones.
    public var commitsAll: Bool { rows(in: .staged).isEmpty }

    /// The question asked before discarding `paths`.
    public static func discardMessage(_ paths: [String]) -> String {
        let tail = "Untracked files will be deleted for good. Staged changes are kept."
        if paths.count == 1, let path = paths.first { return "Discard changes to “\(path)”? \(tail)" }
        return "Discard changes to \(paths.count) files? \(tail)"
    }
}

/// How far a branch is from its upstream, as a short line.
public enum GitBranchLine {
    public static func describe(_ summary: GitSummary) -> String {
        guard summary.upstream != nil else { return "Not published" }
        switch (summary.ahead, summary.behind) {
        case (0, 0): return "Up to date"
        case (let ahead, 0): return "\(ahead) to push"
        case (0, let behind): return "\(behind) to pull"
        case (let ahead, let behind): return "\(ahead) to push, \(behind) to pull"
        }
    }
}

/// One repository's Source Control screen: its status, read again whenever
/// the Mac reports the working tree changed, and the changes the screen asks
/// for. The screen owns it.
@MainActor
@Observable
public final class SourceControlController {
    public enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    public let server: ServerModel
    public let repository: RepositoryId
    public private(set) var phase: Phase = .loading
    public private(set) var status: GitStatus?
    public private(set) var changes = SourceControlChanges([])
    /// A change, push or draft under way; others wait for it.
    public private(set) var busy = false
    /// What the last change the user asked for failed with, until the next one.
    public private(set) var failure: String?
    public private(set) var pullRequests: [GitPullRequest]?
    public private(set) var pullRequestsFailure: String?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var following = false

    public init(server: ServerModel, repository: RepositoryId) {
        self.server = server
        self.repository = repository
    }

    public var summary: GitSummary? { status?.summary ?? server.gitSummaries[repository] ?? nil }

    /// Watches the repository and reads its status. The server reports
    /// working tree changes as `gitChanged`, which updates the repository's
    /// summary; each new summary reads the status again, so the list follows
    /// the Mac without polling.
    public func start() {
        server.watchGit(repository)
        refresh()
        guard !following else { return }
        following = true
        follow()
    }

    private func follow() {
        let seen = (server.gitSummaries[repository], server.status)
        withObservationTracking {
            _ = server.gitSummaries[repository]
            _ = server.status
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                follow()
                // Other repositories' summaries change the same dictionary;
                // a connection that came back may have missed reports.
                let reconnected = server.status == .connected && seen.1 != .connected
                if server.gitSummaries[repository] != seen.0 || reconnected { refresh() }
            }
        }
    }

    /// Reads the status again; a request during a read reads once more after it.
    public func refresh() {
        guard !refreshing else {
            refreshAgain = true
            return
        }
        refreshing = true
        Task {
            defer {
                refreshing = false
                if refreshAgain {
                    refreshAgain = false
                    refresh()
                }
            }
            do {
                guard case .status(let next) = try await server.git(repository, .status(local: true)) else {
                    throw ConnectError.failed("The Mac gave an unexpected reply.")
                }
                if next != status {
                    status = next
                    changes = SourceControlChanges(next.files)
                }
                phase = .loaded
            } catch {
                // Keep showing what was read; only a first read fails the screen.
                if status == nil { phase = .failed(error.localizedDescription) }
            }
        }
    }

    // MARK: Changes

    /// Runs `action`, then reads the status again. Nil on success, else why it failed.
    @discardableResult
    public func perform(_ action: GitAction) async -> String? {
        guard !busy else { return "Another change is under way." }
        busy = true
        failure = nil
        defer {
            busy = false
            refresh()
        }
        do {
            _ = try await server.git(repository, action)
            return nil
        } catch {
            failure = error.localizedDescription
            return failure
        }
    }

    public func stage(_ paths: [String]) async -> String? { await perform(.stage(paths.map { ServerPath($0) })) }
    public func unstage(_ paths: [String]) async -> String? { await perform(.unstage(paths.map { ServerPath($0) })) }
    public func discard(_ paths: [String]) async -> String? { await perform(.discard(paths.map { ServerPath($0) })) }
    public func push() async -> String? { await perform(.push(setUpstream: false)) }
    public func pull() async -> String? { await perform(.pull) }

    /// Commits the staged changes, or every change when none are staged.
    public func commit(message: String, amend: Bool) async -> String? {
        await perform(.commit(message: message, stageAll: changes.commitsAll, amend: amend))
    }

    /// A commit message the repository's coding agent wrote for the changes.
    public func draftCommitMessage() async throws -> String {
        try await draft(.draftCommitMessage).message
    }

    /// A pull request's title and description the coding agent wrote.
    public func draftPullRequest() async throws -> GitDraft {
        try await draft(.draftPullRequest(base: nil))
    }

    private func draft(_ action: GitAction) async throws -> GitDraft {
        guard case .draft(let draft) = try await server.git(repository, action) else {
            throw ConnectError.failed("The Mac gave an unexpected reply.")
        }
        return draft
    }

    /// A file's diff, of the index when `staged`.
    public func diff(_ path: String, staged: Bool) async throws -> GitDiff {
        let request = GitDiffRequest(path: ServerPath(path), staged: staged, lineLimit: 5_000)
        guard case .diff(let diff) = try await server.git(repository, .diff(request)) else {
            throw ConnectError.failed("The Mac gave an unexpected reply.")
        }
        return diff
    }

    // MARK: Pull requests

    /// Reads the repository's open pull requests with their checks.
    public func loadPullRequests() async {
        do {
            guard case .pullRequests(let list) = try await server.git(repository, .pullRequest(.list(filter: .open, limit: 50, checks: true))) else {
                throw ConnectError.failed("The Mac gave an unexpected reply.")
            }
            pullRequests = list
            pullRequestsFailure = nil
        } catch {
            pullRequestsFailure = error.localizedDescription
        }
    }

    /// Pushes the branch and opens a pull request for it.
    public func createPullRequest(title: String, body: String, draft: Bool) async throws -> GitPullRequest? {
        let action = GitAction.pullRequest(.create(title: title, body: body, baseBranch: nil, draft: draft))
        let reply = try await server.git(repository, action)
        await loadPullRequests()
        refresh()
        if case .pullRequest(let created) = reply { return created }
        return nil
    }

    /// Merges a pull request, guarded by the head it was shown with.
    public func merge(_ pullRequest: GitPullRequest, method: GitMergeMethod, deleteBranch: Bool) async throws {
        let action = GitAction.pullRequest(.merge(number: pullRequest.number, method: method, deleteBranch: deleteBranch,
                                                  expectedHead: pullRequest.headOid.isEmpty ? nil : pullRequest.headOid))
        _ = try await server.git(repository, action)
        await loadPullRequests()
        refresh()
    }
}

/// A repository's commit history, a page at a time.
@MainActor
@Observable
public final class GitHistoryController {
    public let server: ServerModel
    public let repository: RepositoryId
    public private(set) var commits: [GitCommit] = []
    public private(set) var failure: String?
    public private(set) var loading = false
    /// More commits may follow the last page.
    public private(set) var hasMore = true
    @ObservationIgnored public var pageSize: UInt32 = 100

    public init(server: ServerModel, repository: RepositoryId) {
        self.server = server
        self.repository = repository
    }

    /// Reads the first page again, replacing the list.
    public func reload() async {
        await load(skip: 0)
    }

    /// Reads the next page. After a failure only `reload` tries again, so a
    /// list scrolled to its end doesn't retry in a loop.
    public func loadMore() async {
        guard hasMore, !loading, failure == nil else { return }
        await load(skip: UInt32(commits.count))
    }

    private func load(skip: UInt32) async {
        loading = true
        defer { loading = false }
        do {
            guard case .log(let page) = try await server.git(repository, .log(maxCount: pageSize, skip: skip)) else {
                throw ConnectError.failed("The Mac gave an unexpected reply.")
            }
            commits = skip == 0 ? page : GitHistory.appending(page, to: commits)
            hasMore = page.count >= Int(pageSize)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// Pure helpers for commit history.
public enum GitHistory {
    /// `page` after `commits`, skipping commits already listed, such as when
    /// a new commit shifted the pages.
    public static func appending(_ page: [GitCommit], to commits: [GitCommit]) -> [GitCommit] {
        let known = Set(commits.map(\.hash))
        return commits + page.filter { !known.contains($0.hash) }
    }

    /// The commit's author date, from Git's ISO 8601.
    public static func date(_ commit: GitCommit) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: commit.authorDate) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: commit.authorDate)
    }

    /// Branch and tag names to show beside a commit; HEAD alone says nothing.
    public static func refLabels(_ commit: GitCommit) -> [String] {
        commit.refs.filter { $0.kind != .head }.map(\.name)
    }
}
