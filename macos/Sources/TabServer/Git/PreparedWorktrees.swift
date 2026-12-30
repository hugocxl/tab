import Darwin
import Foundation
import TabCore
import TabProtocol

/// Worktrees checked out ahead of time. Filling a new worktree with a repository's files is
/// most of what making one takes, so once a project makes lanes Tab keeps the next ones' files
/// ready: detached worktrees beside where worktrees go. A new worktree claims one, which moves
/// the folder and starts the branch, touching only the files that changed since.
///
/// The first one Git fills is the seed, which stays: the rest are APFS clones of it, made in a
/// fraction of the time and sharing its disk space, so lanes made one right after another don't
/// wait for Git to write every file again. Where files can't be cloned the seed itself is claimed.
///
/// A prepared worktree is only ever a shortcut: whatever is wrong with it, it is thrown away
/// and the worktree is made the ordinary way. A repository's go once unused for `lifetime`.
/// Adapted from Orca's worktree preparation pool and T3 Code's checkout cache; see
/// `THIRD_PARTY_NOTICES.md`.
final class PreparedWorktrees: @unchecked Sendable {
    struct Prepared: Sendable {
        var path: String
        var repository: String
        var identity: GitService.FileIdentity
        /// What it has checked out.
        var commit: String
    }

    static let lifetime: TimeInterval = 5 * 60
    /// How many repositories have some waiting.
    static let limit = 6
    /// How many wait in one repository: the seed and one to claim at once.
    static let perRepository = 2
    /// Preparing only spends disk space it can spare.
    static let minimumFreeBytes: Int64 = 10 * 1024 * 1024 * 1024
    static let prefix = "tab-prepared-"

    typealias Lock = @Sendable (() throws -> Void) throws -> Void

    private let git: GitCommand
    private let lifetime: TimeInterval
    private let state = NSCondition()
    /// Those that wait for each repository folder, its seed first.
    private var ready: [String: [Prepared]] = [:]
    /// The folders one is being filled or refreshed for.
    private var filling: Set<String> = []
    /// Folders whose files can't be cloned, as on a disk that isn't APFS.
    private var uncloneable: Set<String> = []
    private var lastUsed: [String: Date] = [:]
    private let queue = DispatchQueue(label: "tab.prepared-worktrees", qos: .userInitiated, attributes: .concurrent)

    init(git: GitCommand, lifetime: TimeInterval = PreparedWorktrees.lifetime) {
        self.git = git
        self.lifetime = lifetime
    }

    /// Whether a worktree's folder is one prepared here, by this server or another.
    static func isPrepared(_ path: String) -> Bool { (path as NSString).lastPathComponent.hasPrefix(prefix) }

    /// A name for a prepared worktree's folder, which says the server that owns it.
    static func name() -> String { "\(prefix)\(getpid())-\(UUID().uuidString.prefix(8).lowercased())" }

    /// Has worktrees of `repository` at `base` ready, filling what is missing in the background,
    /// the first at `path`. `lock` runs its body while no other change is made to the repository.
    func prepare(repository: String, base: String, path: @escaping @Sendable () throws -> String, lock: @escaping Lock) {
        let starts = state.withLock { () -> Bool in
            lastUsed[repository] = Date()
            guard !filling.contains(repository),
                  ready[repository] != nil || Set(ready.keys).union(filling).count < Self.limit else { return false }
            filling.insert(repository)
            return true
        }
        guard starts else { return }
        queue.async { [self] in
            do {
                try top(up: repository, base: base, path: path, lock: lock)
            } catch {
                ServerLog.error("no worktree of \(repository) prepared: \((error as? ServiceError)?.message ?? "\(error)")")
            }
            state.withLock {
                filling.remove(repository)
                state.broadcast()
            }
            expireLater(repository)
        }
    }

    /// Waits for one being filled when none is ready: it started first, so it is done sooner
    /// than another would be. Call without holding the repository's lock, which filling takes.
    func waitForFilling(_ repository: String) {
        let deadline = Date().addingTimeInterval(GitCommand.localTimeout)
        state.withLock {
            while ready[repository] == nil, filling.contains(repository) {
                guard state.wait(until: deadline) else { return }
            }
        }
    }

    /// Makes `branch` at `commit` in a prepared worktree, noting it started from `base`, and moves
    /// it to `target`, an empty folder. False, leaving `target` empty and no branch, when none is
    /// ready or it can't be used. Call holding the repository's lock.
    func claim(repository: String, branch: String, base: String, commit: String, target: String) -> Bool {
        guard let prepared = take(repository), GitService.identity(prepared.path) == prepared.identity,
              let refs = GitRefs(prepared.path) else { return false }
        let git = git
        if prepared.commit != commit {
            // Only the files that changed since are written.
            guard (try? git.run(prepared.path, ["switch", "--quiet", "--discard-changes", "--detach", commit])) != nil else {
                discard(prepared)
                return false
            }
        }
        guard rmdir(target) == 0 else {
            discard(prepared)
            return false
        }
        // Its files are right already. Naming the branch by hand leaves the index alone, which
        // `git switch` writes again whole, and each step stands on its own, so all run at once.
        let own = refs.directory
        let steps: [(String, [String])] = [
            (repository, ["branch", "--no-track", "--", branch, commit]),
            (repository, ["--git-dir=" + own, "symbolic-ref", "-m", "branch: Created from \(commit)", "HEAD", "refs/heads/\(branch)"]),
            (repository, ["worktree", "move", "--", prepared.path, target]),
            (repository, ["config", GitRepository.baseKey(branch), base]),
        ]
        let results = concurrently(steps) { step in Result { _ = try git.run(step.0, step.1) } }
        func failure(_ index: Int) -> Error? {
            if case .failure(let error) = results[index] { return error }
            return nil
        }
        // The base is only a label: losing it costs nothing.
        guard let error = failure(0) ?? failure(1) ?? failure(2) else { return true }
        ServerLog.error("prepared worktree not made \(target): \((error as? ServiceError)?.message ?? "\(error)")")
        if failure(2) == nil {
            _ = git.optionalText(repository, ["worktree", "remove", "--force", "--", target])
        } else {
            discard(prepared)
        }
        // A branch this didn't make is one someone else just did, so it stays.
        if failure(0) == nil { _ = git.optionalText(repository, ["branch", "-D", "--", branch]) }
        mkdir(target, 0o755)
        return false
    }

    var waiting: Int { state.withLock { ready.values.reduce(0) { $0 + $1.count } } }

    // MARK: Private

    /// One to give away: a spare, else a clone of the seed, else the seed.
    private func take(_ repository: String) -> Prepared? {
        let (spare, seed) = state.withLock { () -> (Prepared?, Prepared?) in
            lastUsed[repository] = Date()
            guard let waiting = ready[repository], let seed = waiting.first else { return (nil, nil) }
            if waiting.count > 1 { return (ready[repository]?.removeLast(), nil) }
            return (nil, seed)
        }
        if let spare { return spare }
        guard let seed else { return nil }
        if let copy = clone(seed, lock: { try $0() }) { return copy }
        return state.withLock {
            guard ready[repository]?.first?.path == seed.path else { return nil }
            return ready.removeValue(forKey: repository)?.first
        }
    }

    /// Fills the seed or brings it to where `base` is now, then clones it until enough wait.
    private func top(up repository: String, base: String, path: () throws -> String, lock: @escaping Lock) throws {
        // A checkout hook may set a worktree up by its path or branch, so with one every worktree is
        // made in place, and those already waiting go.
        guard !Self.hasCheckoutHook(repository, git: git) else {
            state.withLock { ready.removeValue(forKey: repository) ?? [] }.forEach(discard)
            return
        }
        let commit = try GitRefs(repository)?.tip(base) ?? git.text(repository, ["rev-parse", "--verify", "\(base)^{commit}"])
        let stale = state.withLock { () -> Prepared? in
            guard let seed = ready[repository]?.first, seed.commit != commit else { return nil }
            // Out of reach while its files change.
            ready[repository]?.removeFirst()
            if ready[repository]?.isEmpty == true { ready[repository] = nil }
            return seed
        }
        if var seed = stale {
            do {
                try git.run(seed.path, GitCommand.checkoutArguments + ["switch", "--quiet", "--discard-changes", "--detach", commit],
                            timeout: GitCommand.networkTimeout)
            } catch {
                discard(seed)
                throw error
            }
            seed.commit = commit
            add(seed, first: true)
            settleLater(seed)
        } else if state.withLock({ ready[repository] == nil }) {
            guard let seed = try fill(repository: repository, commit: commit, path: try path(), lock: lock) else { return }
            add(seed, first: true)
            settleLater(seed)
        }
        var isRefilled = false
        while let seed = state.withLock({ () -> Prepared? in
            guard let waiting = ready[repository], waiting.count < Self.perRepository else { return nil }
            return waiting.first
        }) {
            if let copy = clone(seed, lock: lock) {
                add(copy, first: false)
                continue
            }
            // Where files can't be cloned the seed is all there is. Else something is wrong with it: one new try.
            guard !isRefilled, !state.withLock({ uncloneable.contains(repository) }) else { return }
            isRefilled = true
            let isOurs = state.withLock { () -> Bool in
                guard ready[repository]?.first?.path == seed.path else { return false }
                ready[repository]?.removeFirst()
                if ready[repository]?.isEmpty == true { ready[repository] = nil }
                return true
            }
            if isOurs { discard(seed) }
            guard let fresh = try fill(repository: repository, commit: commit, path: try path(), lock: lock) else { return }
            add(fresh, first: true)
            settleLater(fresh)
        }
    }

    private func add(_ prepared: Prepared, first: Bool) {
        state.withLock {
            ready[prepared.repository, default: []].insert(prepared, at: first ? 0 : ready[prepared.repository]?.count ?? 0)
            state.broadcast()
        }
    }

    private func fill(repository: String, commit: String, path: String, lock: Lock) throws -> Prepared? {
        // A location that puts folders inside each worktree's own leaves nowhere to keep one.
        guard Self.isPrepared(path) else { return nil }
        // Submodules can't be moved.
        guard !FileManager.default.fileExists(atPath: repository + "/.gitmodules") else { return nil }
        let folder = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let free = try? URL(fileURLWithPath: folder).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        if let free, free < Self.minimumFreeBytes { return nil }
        guard let prepared = try register(path, repository: repository, commit: commit, lock: lock) else {
            throw gitError("The prepared worktree is missing")
        }
        do {
            try git.run(path, GitCommand.checkoutArguments + ["reset", "--hard", "--quiet"], timeout: GitCommand.networkTimeout)
        } catch {
            discard(prepared)
            throw error
        }
        return prepared
    }

    /// Makes an empty worktree at `path`. Only this touches the repository; the worktree's files
    /// are its own, so they fill without holding up anyone's Git.
    private func register(_ path: String, repository: String, commit: String, lock: Lock) throws -> Prepared? {
        try lock { try self.git.run(repository, ["worktree", "add", "--detach", "--no-checkout", "--", path, commit]) }
        return GitService.identity(path).map { Prepared(path: path, repository: repository, identity: $0, commit: commit) }
    }

    /// A worktree like `seed`, its files cloned. Nil when they can't be, or the seed isn't as Git left it.
    private func clone(_ seed: Prepared, lock: Lock) -> Prepared? {
        guard !state.withLock({ uncloneable.contains(seed.repository) }), let from = GitRefs(seed.path),
              let names = try? FileManager.default.contentsOfDirectory(atPath: seed.path).filter({ $0 != ".git" }) else { return nil }
        let path = (seed.path as NSString).deletingLastPathComponent + "/" + Self.name()
        guard let copy = try? register(path, repository: seed.repository, commit: seed.commit, lock: lock) else { return nil }
        // A folder is cloned whole by the kernel; a few at once is as fast as APFS goes.
        let lanes = min(8, names.count)
        let failures = concurrently(Array(0..<lanes)) { lane -> Int32 in
            for index in stride(from: lane, to: names.count, by: lanes) {
                guard clonefile(seed.path + "/" + names[index], path + "/" + names[index], UInt32(CLONE_NOFOLLOW)) == 0 else { return errno }
            }
            return 0
        }.filter { $0 != 0 }
        if failures.contains(where: { $0 == ENOTSUP || $0 == EXDEV }) {
            state.withLock { _ = uncloneable.insert(seed.repository) }
        }
        guard failures.isEmpty, let to = GitRefs(path),
              let data = FileManager.default.contents(atPath: from.directory + "/index"),
              let index = GitIndex(data)?.moved(from: seed.path, to: path),
              (try? index.write(to: URL(fileURLWithPath: to.directory + "/index"), options: .atomic)) != nil else {
            discard(copy)
            return nil
        }
        return copy
    }

    /// Has Git write the seed's index again, a second after the files. Git trusts an index only over
    /// files older than it, to the second, so until then every status of the worktree, and of the
    /// lanes it becomes, reads every file again.
    private func settleLater(_ seed: Prepared) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.1) { [weak self] in
            guard let self, state.withLock({ self.ready[seed.repository]?.first?.path == seed.path }) else { return }
            _ = try? git.run(seed.path, ["status", "--porcelain"], environment: ["GIT_OPTIONAL_LOCKS": "1"])
        }
    }

    private func expireLater(_ repository: String) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + lifetime) { [weak self] in
            guard let self else { return }
            let unused = state.withLock { () -> [Prepared] in
                // One used since is looked at again when that use is as old.
                guard let used = self.lastUsed[repository], Date().timeIntervalSince(used) >= self.lifetime * 0.99,
                      !self.filling.contains(repository) else { return [] }
                self.lastUsed[repository] = nil
                return self.ready.removeValue(forKey: repository) ?? []
            }
            unused.forEach(discard)
        }
    }

    private func discard(_ prepared: Prepared) {
        guard GitService.identity(prepared.path) == prepared.identity else { return }
        Self.remove(prepared.path, repository: prepared.repository, git: git)
    }

    private static func remove(_ path: String, repository: String, git: GitCommand) {
        guard isPrepared(path) else { return }
        _ = git.optionalText(repository, ["worktree", "remove", "--force", "--", path])
    }

    /// Removes the worktrees of `repository` prepared by a server that stopped before they were
    /// claimed. Reads Git's own records, so a repository without any starts no process.
    func removeAbandoned(in repository: String) {
        let records = repository + "/.git/worktrees"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: records)) ?? [] where name.hasPrefix(Self.prefix) {
            // A claimed worktree keeps its record's name, so only the folder it points at counts.
            guard let link = try? String(contentsOfFile: "\(records)/\(name)/gitdir", encoding: .utf8) else { continue }
            let path = (link.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).deletingLastPathComponent
            guard Self.isPrepared(path), let owner = Self.owner(path), owner != getpid(),
                  kill(owner, 0) != 0, errno == ESRCH else { continue }
            Self.remove(path, repository: repository, git: git)
        }
    }

    /// The server that prepared the worktree at `path`.
    static func owner(_ path: String) -> pid_t? {
        (path as NSString).lastPathComponent.dropFirst(prefix.count).split(separator: "-").first.flatMap { pid_t($0) }
    }

    /// Whether Git runs a hook of the repository once a worktree is checked out.
    static func hasCheckoutHook(_ repository: String, git: GitCommand) -> Bool {
        guard let hook = try? GitRepository(path: repository, git: git).gitPath("hooks/post-checkout") else { return true }
        return FileManager.default.isExecutableFile(atPath: hook)
    }
}

extension GitService {
    public func removeAbandonedWorktrees(in repositories: [RepositoryDescriptor]) {
        let folders = repositories.filter { !$0.home && $0.kind == nil }.map(\.directory.rawValue)
        DispatchQueue.global(qos: .utility).async { [prepared] in folders.forEach(prepared.removeAbandoned) }
    }

    public func prepareWorktree(of id: RepositoryId, base: String?, home: String) {
        DispatchQueue.global(qos: .utility).async { [self] in
            guard let root = try? catalog.repository(id), !root.home, root.kind == nil, !Catalog.isGone(root),
                  let settings = try? branchSettings(of: root) else { return }
            let directory = root.directory.rawValue
            let start = base ?? GitRefs(directory)?.branch ?? git.optionalText(directory, ["symbolic-ref", "--quiet", "--short", "HEAD"]) ?? "HEAD"
            guard !start.isEmpty, !start.hasPrefix("-") else { return }
            prepared.prepare(repository: directory, base: start, path: {
                canonical(try TabConfig.worktreeDirectory(location: settings.worktreeLocation, repositoryName: root.name,
                                                          repositoryDirectory: directory, branch: PreparedWorktrees.name(),
                                                          home: home))
            }, lock: { [self] body in try lock(forRepository: directory).writing(body) })
        }
    }
}
