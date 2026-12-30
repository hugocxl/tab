import Foundation
import TabCore
import TabProtocol

/// How far a lane's base has moved: the base against its remote, so new work doesn't start from old
/// code, and the lane against its base, so a thread hears of changes it will have to merge with.
/// The limit, and refusing until the caller says otherwise, follow Orca; see `THIRD_PARTY_NOTICES.md`.
extension ProjectLaneGit {
    /// Commits behind at which work on old code costs more than bringing it up to date.
    static let staleAfter = 20

    /// The remote branch a local one follows, as of the last fetch.
    struct Upstream: Sendable {
        var remote: String
        var branch: String
        var commit: String
        var name: String { "\(remote)/\(branch)" }
    }

    /// The remote branch `base` follows, else the one of its name on `origin`. Nil without one, or when only Git can tell.
    func upstream(of base: String, in directory: String) -> Upstream? {
        guard let refs = GitRefs(directory) else { return nil }
        let followed = refs.upstream(of: base)
        let (remote, branch) = (followed?.remote ?? "origin", followed?.branch ?? base)
        return refs.commit("refs/remotes/\(remote)/\(branch)").map { Upstream(remote: remote, branch: branch, commit: $0) }
    }

    /// How far `base` and the remote branch it follows are apart.
    func lag(of base: String, in directory: String) -> (upstream: Upstream, ahead: Int, behind: Int)? {
        guard let refs = GitRefs(directory), let tip = refs.tip(base), let upstream = upstream(of: base, in: directory),
              let apart = divergence(from: upstream.commit, to: tip, common: refs.common, in: directory) else { return nil }
        return (upstream, apart.ahead, apart.behind)
    }

    /// Why a lane shouldn't start from `base` as it is; nil when it is recent enough, or nothing says it isn't.
    func staleBase(_ base: String, in root: RepositoryDescriptor) -> String? {
        let directory = root.directory.rawValue
        guard let lag = lag(of: base, in: directory), lag.behind > Self.staleAfter else { return nil }
        let update = lag.ahead > 0
            ? "It also has \(lag.ahead) commit\(lag.ahead == 1 ? "" : "s") of its own, so ask the user how to bring it up to date"
            : currentBranch(directory) == base
            ? "Update it first with `git -C '\(directory)' pull --ff-only`"
            : "Update it first with `git -C '\(directory)' fetch \(lag.upstream.remote) \(lag.upstream.branch):\(base)`"
        return "\(root.name)'s \(base) is \(lag.behind) commits behind \(lag.upstream.name), so the thread would start from old code. "
            + "\(update), or pass --allow-stale-base to start from it anyway."
    }

    /// What `lane`'s thread should know of its base: it is far ahead, or changed files the lane changes too.
    func drift(_ lane: ProjectLane, _ ends: Ends) -> String? {
        guard let branch = lane.branch, let base = lane.base, branch != base,
              let apart = divergence(lane, ends), apart.behind > 0 else { return nil }
        let theirs = changedFiles(lane.directory, "\(ends.branch)...\(ends.base)", common: ends.common) ?? []
        let both = apart.ahead == 0 ? [] : Set(theirs).intersection(changedFiles(lane, ends) ?? []).sorted()
        guard apart.behind > Self.staleAfter || !both.isEmpty else { return nil }
        let commits = "\(apart.behind) new commit\(apart.behind == 1 ? "" : "s")"
        let files = both.isEmpty ? "" : ", which also change files you changed: " + both.prefix(5).map { "`\($0)`" }.joined(separator: ", ")
            + (both.count > 5 ? " and \(both.count - 5) more" : "")
        return "- `\(lane.directory)`: `\(base)` has \(commits) that `\(branch)` lacks\(files). "
            + "Merge `\(base)` into your branch there before more work, unless your task says otherwise."
    }
}

/// What threads are to be told of their lanes' bases with their next message. Git is asked before
/// the message goes to the agents' queue, and a base is mentioned once for each commit it moves to.
final class ProjectLaneDriftNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [SessionId: String] = [:]
    /// Per thread and lane, the base's commit it last heard of.
    private var told: [SessionId: [RepositoryId: String]] = [:]

    /// Works out what `session`, working in `lanes`, should hear.
    func prepare(_ session: SessionId, lanes: [ProjectLane], git: ProjectLaneGit) {
        let known = lock.withLock { told[session] ?? [:] }
        let found = concurrently(lanes) { lane -> (RepositoryId, String, String)? in
            guard let ends = ProjectLaneGit.Ends(lane), known[lane.worktree] != ends.base,
                  let note = git.drift(lane, ends) else { return nil }
            return (lane.worktree, ends.base, note)
        }.compactMap(\.self)
        guard !found.isEmpty else { return }
        lock.withLock {
            for (lane, base, _) in found { told[session, default: [:]][lane] = base }
            waiting[session] = "<lane-base-moved>\n" + found.map(\.2).joined(separator: "\n") + "\n</lane-base-moved>"
        }
    }

    /// The note waiting for `session`, which it now gets.
    func take(_ session: SessionId) -> String? { lock.withLock { waiting.removeValue(forKey: session) } }

    func forget(_ session: SessionId) {
        lock.withLock {
            waiting[session] = nil
            told[session] = nil
        }
    }
}

extension Server {
    /// Before a message reaches `session`: looks at how far its lanes' bases moved. Blocks on Git.
    func noteLaneDrift(_ session: SessionId) {
        let lanes = agents.lanes(of: session).filter { $0.branch != nil && $0.base != nil }
        if !lanes.isEmpty { laneDriftNotes.prepare(session, lanes: lanes, git: laneGit) }
    }

    /// Asks the remote for `base`'s newest commits in the background, at most every ten minutes, so
    /// the next lane knows whether it would start from old code. Changes no local branch.
    func refreshUpstream(of repository: RepositoryId, base: String?) {
        guard let root = try? catalog.repository(repository) else { return }
        let directory = root.directory.rawValue
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let git = laneGit
            guard let base = base ?? git.currentBranch(directory), let refs = GitRefs(directory),
                  let upstream = git.upstream(of: base, in: directory), !upstream.remote.hasPrefix("-"),
                  upstreamFetches.isDue(refs.common + "\0" + upstream.name, common: refs.common) else { return }
            // Not `FETCH_HEAD`: someone may be about to use the one they fetched.
            let fetch = ["-c", "maintenance.auto=false", "fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--quiet",
                         "--", upstream.remote, "+refs/heads/\(upstream.branch):refs/remotes/\(upstream.name)"]
            do { _ = try git.git.network(directory, fetch) } catch {
                ServerLog.info("\(root.name): \(upstream.name) not fetched in the background: \(error)")
                return
            }
            if git.upstream(of: base, in: directory)?.commit != upstream.commit { broadcast(.gitChanged(repository: repository)) }
        }
    }
}

/// When each remote branch was last asked for, so background fetches stay rare, failed ones too.
final class UpstreamFetches: @unchecked Sendable {
    static let interval: TimeInterval = 10 * 60
    private let lock = NSLock()
    private var asked: [String: Date] = [:]

    /// Whether `key` is due for a fetch, which then counts as made. A fetch the user made counts too.
    func isDue(_ key: String, common: String, now: Date = Date()) -> Bool {
        let fetched = (try? FileManager.default.attributesOfItem(atPath: common + "/FETCH_HEAD"))?[.modificationDate] as? Date
        return lock.withLock {
            let latest = max(asked[key] ?? .distantPast, fetched ?? .distantPast)
            guard now.timeIntervalSince(latest) >= Self.interval else { return false }
            asked[key] = now
            return true
        }
    }
}
