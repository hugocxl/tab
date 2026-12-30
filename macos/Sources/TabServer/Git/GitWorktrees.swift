import Darwin
import Foundation
import TabCore
import TabProtocol

/// Creating, registering and removing worktree repositories.
extension GitService {
    func performWorktree(owner: RepositoryId, intent: WorktreeIntent) throws -> GitReply {
        let subject = try catalog.repository(owner)
        let removing: Bool
        let created: RepositoryId?
        switch intent.action {
        case .create(let repository, _, _, _), .register(let repository, _), .checkoutPullRequest(let repository, _, _):
            (removing, created) = (false, repository)
        case .remove:
            (removing, created) = (true, nil)
        }
        let parentRepository: RepositoryDescriptor
        if removing {
            guard let parentId = subject.parentId else { throw gitError("Missing worktree parent") }
            parentRepository = try catalog.repository(parentId)
        } else {
            parentRepository = subject
        }
        let repo = parentRepository.directory.rawValue
        // Fetching talks to the network, so it happens before the lock that
        // other worktree actions on this repository wait for.
        var fetchedStart: String?
        if case .create(_, _, _, let base?) = intent.action, intent.options?.fetchBase == true, !base.hasPrefix("-") {
            fetchedStart = remoteStart(GitRepository(path: repo, git: git), base: base)
        }
        if case .create = intent.action { prepared.waitForFilling(repo) }
        /// A worktree whose files are in place, or the whole answer.
        enum Step { case created(NewWorktree), answered(GitReply) }
        let step = try lock(forRepository: repo).writing { () throws -> Step in
            let reserved = [owner, parentRepository.id] + (created.map { [$0] } ?? [])
            return try operations.reserve(reserved, removal: removing ? canonical(subject.directory.rawValue) : nil) {
                _ = try catalog.repository(parentRepository.id)
                _ = try catalog.repository(owner)
                let run = try commandsToRun(intent, root: parentRepository, removing: removing)
                switch intent.action {
                case .create(let repository, let directory, let branch, let base):
                    return .created(try create(parent: subject, repository: repository, directory: directory, branch: branch,
                                               base: base, name: intent.options?.name, commands: run, start: fetchedStart))
                case .checkoutPullRequest(let repository, let directory, let number):
                    try validateParent(subject, repository: repository, directory: directory)
                    if FileManager.default.fileExists(atPath: directory.rawValue) {
                        throw gitError("Worktree directory already exists")
                    }
                    let branch = try github.prepareWorktree(GitRepository(path: repo, git: git), number: number)
                    return .created(try create(parent: subject, repository: repository, directory: directory, branch: branch,
                                               base: nil, name: nil, commands: run, validated: true))
                case .register(let repository, let directory):
                    return .answered(try register(parent: subject, repository: repository, directory: directory,
                                                  name: intent.options?.name))
                case .remove(let expected):
                    return .answered(try remove(subject, repo: repo, expected: expected, commands: run,
                                                reportFailure: intent.options?.runCommands == true))
                }
            }
        }
        switch step {
        case .answered(let reply): return reply
        case .created(let worktree):
            return try operations.reserve([worktree.descriptor.id], removal: nil) { try finish(worktree, parent: subject) }
        }
    }

    /// A worktree on disk that the catalog doesn't have yet.
    private struct NewWorktree {
        var descriptor: RepositoryDescriptor
        var branch: String
        /// Undoing its creation keeps a branch that was there before.
        var branchExisted: Bool
        var commands: [BranchCommand]
    }

    /// The commands a worktree action runs, always from the server's own reading of
    /// `settings.json` (the repository's commands only once it is trusted with them):
    /// all the worktree's `open` or `close` commands when the client asks for them,
    /// else those of them the client names. A client can pick among them, never add one.
    private func commandsToRun(_ intent: WorktreeIntent, root: RepositoryDescriptor, removing: Bool) throws -> [BranchCommand] {
        if case .register = intent.action { return [] }
        if intent.options?.runCommands == true {
            let settings = try commands.settings(of: root).worktreeCommands
            return removing ? settings.close : settings.open
        }
        guard let hooks = intent.options?.hooks, !hooks.isEmpty,
              let settings = try? commands.settings(of: root).worktreeCommands else { return [] }
        return Self.allowed(hooks, among: removing ? settings.close : settings.open)
    }

    /// The commands of `runnable` that `hooks` name by command and name, in the
    /// server's order and with its own `repository` flag; any other hook is dropped.
    static func allowed(_ hooks: [WorktreeHook], among runnable: [BranchCommand]) -> [BranchCommand] {
        runnable.filter { command in hooks.contains { $0.command == command.command && $0.name == command.name } }
    }

    // MARK: - Create and register

    private func create(parent: RepositoryDescriptor, repository: RepositoryId, directory: ServerPath, branch: String,
                        base: String?, name: String?, commands open: [BranchCommand], start fetched: String? = nil,
                        validated: Bool = false) throws -> NewWorktree {
        let repo = GitRepository(path: parent.directory.rawValue, git: git)
        let git = git
        let refs = GitRefs(repo.path)
        // Whether hooks run on checkout is looked up as worktrees are prepared, so only its usual place needs a look.
        let hasHook = refs.map { FileManager.default.isExecutableFile(atPath: $0.common + "/hooks/post-checkout") } ?? true
        let start = validated ? base : fetched ?? base
        if !validated { try validateParent(parent, repository: repository, directory: directory) }
        if let base, base.hasPrefix("-") { throw gitError("Invalid base branch") }
        let ((validName, commit), branchExisted) = both({
            both({ Result { if !validated { try repo.validateBranch(branch) } } },
                 { Result { () throws -> String? in
                     // A fetched start stands in for `base`, which must exist all the same.
                     if fetched != nil, let base { try git.run(repo.path, ["rev-parse", "--verify", "\(base)^{commit}"]) }
                     return try start.map { try refs?.tip($0) ?? git.text(repo.path, ["rev-parse", "--verify", "\($0)^{commit}"]) }
                 } })
        }, {
            // A branch only Git can see fails to be made again, which leaves it alone.
            if let refs { return refs.tip(branch) != nil }
            return git.optionalText(repo.path, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"]) != nil
        })
        try validName.get()
        let startCommit = try commit.get()
        try Self.reserveFolder(directory.rawValue)
        let target = canonical(directory.rawValue)
        guard var reserved = Self.identity(target) else { throw gitError("Reserved worktree directory is missing") }
        do {
            if let startCommit, let start, !branchExisted, !hasHook,
               prepared.claim(repository: repo.path, branch: branch, base: start, commit: startCommit, target: target) {
                // Everything is in place.
            } else {
                // A claim that failed put an empty folder back.
                guard let current = Self.identity(target) else { throw gitError("Reserved worktree directory is missing") }
                reserved = current
                try addWorktree(repo, target: target, branch: branch, base: start, reserved: reserved)
            }
        } catch {
            if let current = Self.identity(target), current == reserved { rmdir(target) }
            if !branchExisted { deleteUnusedBranch(repo, branch) }
            throw error
        }
        let descriptor = RepositoryDescriptor(id: repository, directory: ServerPath(target), name: name ?? branch,
                                              kind: .worktree, parentId: parent.id)
        return NewWorktree(descriptor: descriptor, branch: branch, branchExisted: branchExisted, commands: open)
    }

    /// Runs what a new worktree needs before anyone works in it, then adds it to the catalog. Its
    /// commands, such as installing dependencies, may take minutes and touch only its own folder,
    /// so they run without the repository's lock: worktrees made together set up together.
    private func finish(_ worktree: NewWorktree, parent: RepositoryDescriptor) throws -> GitReply {
        let (descriptor, branch, open) = (worktree.descriptor, worktree.branch, worktree.commands)
        let target = descriptor.directory.rawValue
        var setupFailure: String?
        if let clones = try? branchSettings(of: parent).worktreeClones, !clones.isEmpty {
            let failed = Self.clone(clones, from: parent.directory.rawValue, into: target)
            if !failed.isEmpty { setupFailure = "Couldn't clone \(failed.joined(separator: ", ")) into the worktree" }
        }
        if !open.isEmpty {
            do {
                let checkedOut = try GitRepository(path: target, git: git).summary().branch ?? branch
                try commands.run(open, in: target, variables: BranchCommandRunner.variables(
                    repository: parent.directory.rawValue, directory: target, branch: checkedOut, worktree: descriptor))
            } catch let error as ServiceError {
                setupFailure = [setupFailure, error.message].compactMap { $0 }.joined(separator: ". ")
            }
        }
        do {
            try catalog.addWorktreeRepository(descriptor)
        } catch {
            // Without a repository nothing shows the worktree, so undo it.
            let repo = GitRepository(path: parent.directory.rawValue, git: git)
            try lock(forRepository: repo.path).writing {
                _ = git.optionalText(repo.path, ["worktree", "remove", "--force", "--", target])
                if !worktree.branchExisted { deleteUnusedBranch(repo, branch) }
            }
            throw error
        }
        if let setupFailure { return .worktreeSetupFailed(repository: descriptor, message: setupFailure) }
        return .repository(descriptor)
    }

    /// Gives the worktree at `target` copy-on-write clones of `paths` in the
    /// repository folder `source`, such as installed dependencies Git ignores:
    /// on APFS they take no space until either copy changes. Skips paths the
    /// repository lacks or the worktree already has; returns those it couldn't clone.
    static func clone(_ paths: [String], from source: String, into target: String) -> [String] {
        var failed: [String] = []
        for relative in paths {
            guard let clean = TabConfig.clonePath(relative) else { continue }
            let from = (source as NSString).appendingPathComponent(clean)
            let to = (target as NSString).appendingPathComponent(clean)
            var status = stat()
            guard lstat(from, &status) == 0, lstat(to, &status) != 0 else { continue }
            // Neither end may lead outside its folder through a link.
            guard Self.isInside(from, source), Self.isInside((to as NSString).deletingLastPathComponent, target) else {
                failed.append(clean)
                continue
            }
            try? FileManager.default.createDirectory(atPath: (to as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true)
            let flags = copyfile_flags_t(COPYFILE_CLONE | COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW_SRC)
            if copyfile(from, to, nil, flags) != 0 { failed.append(clean) }
        }
        return failed
    }

    private static func isInside(_ path: String, _ root: String) -> Bool {
        let resolved = (path as NSString).resolvingSymlinksInPath
        let base = (root as NSString).resolvingSymlinksInPath
        return resolved == base || resolved.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    /// Fetches the branch `base` tracks (else the same name on `origin`)
    /// and returns the fresh remote copy as a start point. Nil, which starts
    /// from the local branch, when there is no remote or the fetch fails, so
    /// a stale or deleted remote branch is never used.
    private func remoteStart(_ repo: GitRepository, base: String) -> String? {
        let remotes = git.optionalText(repo.path, ["remote"])?.split(separator: "\n").map(String.init) ?? []
        let tracked = git.optionalText(repo.path, ["config", "--get", "branch.\(base).remote"]).flatMap { remotes.contains($0) ? $0 : nil }
        let merge = tracked == nil ? nil : git.optionalText(repo.path, ["config", "--get", "branch.\(base).merge"])
        let name = merge.flatMap { $0.hasPrefix("refs/heads/") ? String($0.dropFirst("refs/heads/".count)) : nil } ?? base
        guard let remote = tracked ?? (remotes.contains("origin") ? "origin" : nil),
              !remote.hasPrefix("-"), !name.hasPrefix("-") else { return nil }
        let ref = "refs/remotes/\(remote)/\(name)"
        do {
            try git.network(repo.path, ["fetch", "--no-tags", "--", remote, "+refs/heads/\(name):\(ref)"])
        } catch {
            return nil
        }
        guard git.optionalText(repo.path, ["rev-parse", "--verify", "--quiet", "\(ref)^{commit}"]) != nil else { return nil }
        return "\(remote)/\(name)"
    }

    /// Deletes a branch a failed creation made, unless a worktree uses it.
    private func deleteUnusedBranch(_ repo: GitRepository, _ branch: String) {
        guard let worktrees = try? repo.worktrees(), !worktrees.contains(where: { $0.branch == branch }) else { return }
        _ = git.optionalText(repo.path, ["branch", "-D", "--", branch])
    }

    private func register(parent: RepositoryDescriptor, repository: RepositoryId, directory: ServerPath,
                          name: String?) throws -> GitReply {
        try validateParent(parent, repository: repository, directory: directory)
        let entry = try validateMember(repo: parent.directory.rawValue, directory: directory.rawValue)
        if entry.prunable { throw gitError("That worktree's folder is gone; Git prunes it, so there is nothing to add") }
        let target = canonical(directory.rawValue)
        if entry.primary || canonical(parent.directory.rawValue) == target {
            throw gitError("This worktree is already the parent repository")
        }
        let folder = (target as NSString).lastPathComponent
        let descriptor = RepositoryDescriptor(id: repository, directory: ServerPath(target),
                                              name: name ?? entry.branch ?? (folder.isEmpty ? "Detached worktree" : folder),
                                              kind: .worktree, parentId: parent.id)
        try catalog.addWorktreeRepository(descriptor)
        return .repository(descriptor)
    }

    private func validateParent(_ parent: RepositoryDescriptor, repository: RepositoryId, directory: ServerPath) throws {
        if parent.home || parent.parentId != nil || parent.kind != nil {
            throw gitError("Worktrees require an ordinary top-level parent")
        }
        if !directory.isAbsolute { throw gitError("Worktree directory must be absolute") }
        let target = canonical(directory.rawValue)
        if (try? catalog.repository(repository)) != nil
            || catalog.children(of: parent.id).contains(where: { canonical($0.directory.rawValue) == target }) {
            throw gitError("Worktree is already registered")
        }
    }

    private func addWorktree(_ repo: GitRepository, target: String, branch: String, base: String?,
                             reserved: FileIdentity) throws {
        // First, so an entry left by a worktree deleted outside Git at this same
        // folder can't pass for one this creation already made.
        try git.run(repo.path, ["worktree", "prune"])
        if let entry = try? validateMember(repo: repo.path, directory: target) {
            if entry.primary || entry.branch != branch { throw gitError("Worktree changed during creation") }
            return
        }
        var arguments = GitCommand.checkoutArguments + ["worktree", "add"]
        // A remote start point would otherwise become the new branch's upstream.
        if base != nil { arguments += ["--no-track", "-b", branch] }
        arguments += ["--", target, base ?? branch]
        do {
            try git.run(repo.path, arguments)
        } catch {
            // A failing post-checkout hook still leaves a usable worktree.
            guard let entry = try? validateMember(repo: repo.path, directory: target),
                  !entry.primary, entry.branch == branch else { throw error }
        }
        if Self.identity(target) != reserved {
            throw gitError("Worktree directory was replaced during creation")
        }
        if let base { recordBase(repo, branch: branch, base: base) }
    }

    /// Only a label for the sidebar: losing it costs nothing.
    private func recordBase(_ repo: GitRepository, branch: String, base: String) {
        _ = git.optionalText(repo.path, ["config", GitRepository.baseKey(branch), base])
    }

    /// Creates the empty folder a new worktree fills, refusing one that exists.
    static func reserveFolder(_ directory: String) throws {
        let parent = (directory as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        } catch {
            throw gitError("Couldn't create \(parent): \(error.localizedDescription)")
        }
        guard mkdir(directory, 0o755) == 0 else {
            if errno == EEXIST { throw gitError("Worktree directory already exists") }
            throw gitError("Couldn't create \(directory): \(String(cString: strerror(errno)))")
        }
    }

    // MARK: - Remove

    /// The worktree's identity and Git state, which a removal must still
    /// match. `ignored` also lists what Git ignores, for the question.
    func inspectRemoval(_ repository: RepositoryDescriptor, ignored: Bool = true) throws -> WorktreeRemoval {
        guard repository.kind == .worktree else { throw gitError("Only a child worktree can be removed from disk") }
        guard let parentId = repository.parentId else { throw gitError("Missing worktree parent") }
        let parent = try catalog.repository(parentId)
        let target = repository.directory.rawValue
        let git = git
        // Together, as a removal asks all of this up to three times.
        let isEmpty = GitCleanliness.shared.isClean(target, git: git, strict: true)
        let ((member, plain), ((head, branch), ignoredPaths)) = both({
            both({ Result { try self.validateMember(repo: parent.directory.rawValue, directory: target) } },
                 { Result { isEmpty ? Data() : try git.run(target, ["status", "--porcelain=v1", "-z", "--untracked-files=all"]) } })
        }, {
            both({ () -> (String?, String?) in
                // Read once: a branch with no commit yet has no head.
                if let refs = GitRefs(target), let head = refs.head, let commit = refs.commit {
                    if case .branch(let name) = head { return (commit, name) }
                    return (commit, nil)
                }
                return both({ git.optionalText(target, ["rev-parse", "--quiet", "--verify", "HEAD"]) },
                            { git.optionalText(target, ["symbolic-ref", "--quiet", "--short", "HEAD"]) })
            },
                 { Result { !ignored ? nil : isEmpty ? [] : try self.ignoredPaths(in: target) } })
        })
        let entry = try member.get()
        if entry.primary || entry.locked { throw gitError("Primary or locked worktrees cannot be removed") }
        var info = stat()
        guard lstat(target, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw gitError("Worktree directory was replaced")
        }
        let status = try plain.get()
        return WorktreeRemoval(directory: repository.directory, device: UInt64(UInt32(bitPattern: info.st_dev)),
                               inode: info.st_ino, dirty: !status.isEmpty, status: status, head: head,
                               branch: branch, ignoredPaths: try ignoredPaths.get())
    }

    /// Up to 50 ignored paths; `--untracked-files=normal` reports a folder
    /// Git ignores whole as one `dir/` entry.
    private func ignoredPaths(in directory: String) throws -> [String] {
        let output = try git.run(directory, ["status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=normal"])
        let entries = output.split(separator: 0).compactMap { String(data: Data($0), encoding: .utf8) }
        return Array(entries.filter { $0.hasPrefix("!! ") }.map { String($0.dropFirst(3)) }.prefix(50))
    }

    /// Removes the worktree, running its `close` commands first. They
    /// can't keep it: when one fails the worktree still goes, and with
    /// `reportFailure` the reply says what failed.
    private func remove(_ repository: RepositoryDescriptor, repo: String, expected: WorktreeRemoval,
                        commands close: [BranchCommand], reportFailure: Bool) throws -> GitReply {
        if try !matches(inspectRemoval(repository, ignored: false), expected) {
            throw gitError("Worktree changed; inspect and confirm removal again")
        }
        let target = repository.directory.rawValue
        try catalog.endSessions(repository: repository.id, directory: canonical(target))
        try WorktreeProcesses.stop(in: target)
        if try !matches(inspectRemoval(repository, ignored: false), expected) {
            throw gitError("Worktree changed while stopping sessions; inspect removal again")
        }
        var closeFailure: String?
        if !close.isEmpty {
            do {
                try commands.run(close, in: target, variables: BranchCommandRunner.variables(
                    repository: repo, directory: target, branch: expected.branch ?? "", worktree: repository))
            } catch let error as ServiceError {
                ServerLog.error("worktree \(repository.name): close commands failed: \(error.message)")
                closeFailure = error.message
            }
        }
        // Without close commands nothing ran since the last look.
        let current = close.isEmpty ? expected : try inspectRemoval(repository, ignored: false)
        if current.device != expected.device || current.inode != expected.inode || current.head != expected.head
            || current.branch != expected.branch {
            throw gitError("Worktree identity changed while its close commands ran; files were preserved")
        }
        let discarded = try Self.moveContentsAside(target, expected: FileIdentity(
            device: Int32(bitPattern: UInt32(truncatingIfNeeded: expected.device)), inode: expected.inode))
        do {
            try git.run(repo, ["worktree", "remove", "--force", "--", target])
        } catch {
            Self.restoreContents(from: discarded, to: target)
            throw error
        }
        Self.deleteInBackground(discarded)
        try catalog.removeWorktreeRepository(repository.id)
        if reportFailure, let closeFailure { return .commandsFailed(message: closeFailure) }
        return .done
    }

    // MARK: - Discarding files

    /// Moves everything but the `.git` file out of the worktree into a
    /// hidden folder beside it, so `git worktree remove` has almost nothing
    /// to delete: a build folder of many files takes longer than Git's timeout.
    /// Works on open folders, never following a link, and only when the worktree
    /// folder is still `expected`, so one swapped for a link moves nothing.
    static func moveContentsAside(_ target: String, expected: FileIdentity? = nil) throws -> String {
        let parentPath = (target as NSString).deletingLastPathComponent
        let name = (target as NSString).lastPathComponent
        let asideName = ".\(name).tab-removing-\(UUID().uuidString)"
        let discarded = (parentPath as NSString).appendingPathComponent(asideName)
        func failure(_ message: String) -> ServiceError {
            gitError("Couldn't clear the worktree's folder: \(message)")
        }
        let parent = open(parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw failure(String(cString: strerror(errno))) }
        defer { close(parent) }
        let folder = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw failure(String(cString: strerror(errno))) }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0 else { throw failure(String(cString: strerror(errno))) }
        if let expected, FileIdentity(device: info.st_dev, inode: info.st_ino) != expected {
            throw gitError("Worktree directory was replaced")
        }
        // Moved whole and given an empty folder with its `.git` in its place, however many files it
        // has. Checked once more where it went, as the name could lead elsewhere by then.
        if renameat(parent, name, parent, asideName) == 0 {
            var now = stat()
            guard fstatat(parent, asideName, &now, AT_SYMLINK_NOFOLLOW) == 0, now.st_ino == info.st_ino, now.st_dev == info.st_dev else {
                renameatx_np(parent, asideName, parent, name, UInt32(RENAME_EXCL))
                throw gitError("Worktree directory was replaced")
            }
            if mkdirat(parent, name, info.st_mode & 0o777) == 0 {
                let empty = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                defer { if empty >= 0 { close(empty) } }
                if empty >= 0, renameat(folder, ".git", empty, ".git") == 0 { return discarded }
                unlinkat(parent, name, AT_REMOVEDIR)
            }
            guard renameatx_np(parent, asideName, parent, name, UInt32(RENAME_EXCL)) == 0 else {
                throw failure("its files are in \(discarded): \(String(cString: strerror(errno)))")
            }
        }
        guard mkdirat(parent, asideName, 0o700) == 0 else { throw failure(String(cString: strerror(errno))) }
        let aside = openat(parent, asideName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard aside >= 0 else {
            let message = String(cString: strerror(errno))
            unlinkat(parent, asideName, AT_REMOVEDIR)
            throw failure(message)
        }
        defer { close(aside) }
        var moved: [String] = []
        do {
            for entry in try entries(of: folder) where entry != ".git" {
                guard renameat(folder, entry, aside, entry) == 0 else {
                    throw failure("\(entry): \(String(cString: strerror(errno)))")
                }
                moved.append(entry)
            }
        } catch {
            for entry in moved where renameat(aside, entry, folder, entry) != 0 {
                ServerLog.error("couldn't restore \(entry) to \(target): \(String(cString: strerror(errno)))")
            }
            unlinkat(parent, asideName, AT_REMOVEDIR)
            throw error
        }
        return discarded
    }

    /// The names in the open folder `fd`, without `.` and `..`.
    private static func entries(of fd: Int32) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0, let stream = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            throw gitError("Couldn't list the worktree's folder: \(String(cString: strerror(errno)))")
        }
        defer { closedir(stream) }
        rewinddir(stream)
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    /// Puts back what `moveContentsAside` moved, when the removal fails,
    /// without following a link at either end.
    static func restoreContents(from discarded: String, to target: String) {
        let from = open(discarded, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let to = open(target, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        defer {
            if from >= 0 { close(from) }
            if to >= 0 { close(to) }
        }
        guard from >= 0, to >= 0 else {
            ServerLog.error("couldn't restore \(discarded) to \(target): \(String(cString: strerror(errno)))")
            return
        }
        for entry in (try? entries(of: from)) ?? [] where renameat(from, entry, to, entry) != 0 {
            ServerLog.error("couldn't restore \(entry) to \(target): \(String(cString: strerror(errno)))")
        }
        rmdir(discarded)
    }

    /// Deletes `discarded` off the request's thread.
    static func deleteInBackground(_ discarded: String) {
        DispatchQueue.global(qos: .utility).async {
            do {
                try FileManager.default.removeItem(atPath: discarded)
            } catch {
                ServerLog.error("couldn't delete \(discarded): \(error)")
            }
        }
    }

    /// Whether a fresh inspection still matches the confirmed one. Ignored
    /// files only inform the question, and programs keep writing them, so
    /// they don't count.
    private func matches(_ current: WorktreeRemoval, _ expected: WorktreeRemoval) -> Bool {
        var current = current
        current.ignoredPaths = expected.ignoredPaths
        return current == expected
    }

    // MARK: - Folder identity

    struct FileIdentity: Equatable {
        var device: Int32
        var inode: UInt64
    }

    static func identity(_ path: String) -> FileIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }
}
