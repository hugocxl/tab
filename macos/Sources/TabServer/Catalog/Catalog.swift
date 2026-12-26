import Darwin
import Foundation
import TabCore
import TabProtocol

/// The server's repositories and the sessions they own, kept in
/// `sessions/catalog.json`. Every change bumps the revision and is saved
/// before it is visible.
final class Catalog: @unchecked Sendable {
    static let retentionSeconds: UInt64 = 7 * 24 * 60 * 60

    let url: URL?
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var state: CatalogState
    /// Called with the new revision after each committed change.
    var onChange: (@Sendable (UInt64) -> Void)?

    /// Opens the catalog in `directory`, or starts one with a Home in
    /// `homeDirectory`. Sessions that were live become ended (when their
    /// screen was saved) or unavailable.
    init(directory: URL?, homeDirectory: String, hasSavedScreen: (SessionId) -> Bool) throws {
        url = directory?.appendingPathComponent("catalog.json")
        var state: CatalogState
        if let url, let data = try? Data(contentsOf: url) {
            do {
                state = try JSONDecoder().decode(CatalogState.self, from: data)
            } catch {
                throw ServiceError(.persistenceFailed, "\(url.path) is damaged: \(error.localizedDescription)")
            }
            try state.validate()
        } else {
            state = CatalogState(homeDirectory: homeDirectory)
        }
        let now = Clock.now()
        for (id, var record) in state.sessions where record.status != .ended || record.endedAt == nil {
            record.status = hasSavedScreen(id) ? .ended : .unavailable
            record.endedAt = record.endedAt ?? now
            state.sessions[id] = record
        }
        self.state = state
        try update { _ in }
    }

    var serverId: ServerId { lock.withLock { state.server } }
    var homeId: RepositoryId { lock.withLock { state.home } }
    var revision: UInt64 { lock.withLock { state.revision } }

    /// Applies `edit` to a copy, saves it, then makes it current.
    @discardableResult
    func update<T>(_ edit: (inout CatalogState) throws -> T) throws -> T {
        let (result, revision): (T, UInt64) = try writeLock.withLock {
            var next = lock.withLock { state }
            let result = try edit(&next)
            next.revision += 1
            try next.validate()
            if let url {
                do {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    try AtomicFile.write(try encoder.encode(next), to: url)
                } catch {
                    throw ServiceError(.persistenceFailed, "Could not save the repository catalog: \(error.localizedDescription)")
                }
            }
            lock.withLock { state = next }
            return (result, next.revision)
        }
        onChange?(revision)
        return result
    }

    private func read<T>(_ body: (CatalogState) throws -> T) rethrows -> T {
        try lock.withLock { try body(state) }
    }

    // MARK: Repositories

    func page(after: RepositoryId?, revision: UInt64?) throws -> CatalogPage {
        try read { state in
            try Self.check(revision, state)
            let visible = state.repositories.values
                .filter { repository in !state.deleting.contains(repository.id) && (after.map { repository.id > $0 } ?? true) }
                .sorted { $0.id < $1.id }
            let repositories = Array(visible.prefix(Limits.catalogPageSize))
            return CatalogPage(server: state.server, home: state.home, revision: state.revision, repositories: repositories,
                               next: visible.count > repositories.count ? repositories.last?.id : nil)
        }
    }

    func repository(_ id: RepositoryId) throws -> RepositoryDescriptor {
        try read { state in
            guard !state.deleting.contains(id), let repository = state.repositories[id] else {
                throw ServiceError.unknownRepository(id)
            }
            return repository
        }
    }

    func repositories() -> [RepositoryDescriptor] {
        read { state in state.repositories.values.filter { !state.deleting.contains($0.id) }.sorted { $0.id < $1.id } }
    }

    /// The repository shown for `directory`, comparing resolved paths.
    func repository(at directory: String) -> RepositoryDescriptor? {
        let target = Self.canonical(directory)
        return repositories().first { Self.canonical($0.directory.rawValue) == target }
    }

    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Applies a repository mutation once per operation. Returns the revision;
    /// a delete leaves the repositories in `deleting` for the caller to clean up.
    func mutate(_ intent: RepositoryIntent) throws -> UInt64 {
        if let receipt = read({ $0.receipts.first { $0.operation == intent.operation } }) {
            guard receipt.mutation == intent.mutation else {
                throw ServiceError(.badRequest, "The operation was already used for another change")
            }
            if let error = receipt.error { throw ServiceError(error.code, error.message) }
            return receipt.revision
        }
        do {
            try intent.mutation.validate()
        } catch {
            throw ServiceError(.badRequest, "The repository change is not valid")
        }
        return try update { state in
            var failure: ErrorReply?
            do {
                try Self.apply(intent.mutation, to: &state)
            } catch {
                failure = errorReply(error)
            }
            state.remember(RepositoryReceipt(operation: intent.operation, mutation: intent.mutation, error: failure,
                                             revision: state.revision + 1), in: \.receipts)
            if let failure { throw ServiceError(failure.code, failure.message) }
            return state.revision + 1
        }
    }

    private static func apply(_ mutation: RepositoryMutation, to state: inout CatalogState) throws {
        switch mutation {
        case .create(let repository):
            guard state.repositories[repository.id] == nil, state.repositories.count < Limits.maxRepositories else {
                throw ServiceError(.badRequest, "The repository already exists or the catalog is full")
            }
            guard repository.directory.isAbsolute, repository.directory.isDirectory else {
                throw ServiceError(.badPath, "\(repository.directory.rawValue) is not a folder")
            }
            try state.validateParent(repository)
            if let parent = repository.parentId, state.deleting.contains(parent) { throw ServiceError.unknownRepository(parent) }
            var repository = repository
            // Only the person's later choice turns a repository's own commands on, never adding it.
            repository.runsSettingsCommands = nil
            state.repositories[repository.id] = repository
        case .rename(let id, let name):
            guard !state.deleting.contains(id), state.repositories[id] != nil else { throw ServiceError.unknownRepository(id) }
            state.repositories[id]?.name = name
        case .setRunsSettingsCommands(let id, let enabled):
            guard !state.deleting.contains(id), let repository = state.repositories[id] else { throw ServiceError.unknownRepository(id) }
            guard !repository.home, !repository.isProject, repository.parentId == nil else {
                throw ServiceError(.badRequest, "Only a repository you added runs its own settings commands")
            }
            state.repositories[id]?.runsSettingsCommands = enabled ? true : nil
        case .delete(let id):
            guard id != state.home else { throw ServiceError(.badRequest, "Home can't be removed") }
            guard state.repositories[id] != nil else { throw ServiceError.unknownRepository(id) }
            state.deleting.insert(id)
            for child in state.repositories.values where child.parentId == id {
                state.deleting.insert(child.id)
            }
        case .pruneWorktree(let id):
            // Forgetting one already gone from the catalog is done.
            guard let repository = state.repositories[id], !state.deleting.contains(id) else { return }
            try checkForgettable(repository, state)
            // Like a delete, its sessions and saved output go before it does.
            state.deleting.insert(id)
        }
    }

    /// Throws, saying what to do instead, unless `repository` is a worktree
    /// whose folder is gone while its parent's remains: a parent folder gone
    /// too more likely means a disk that isn't mounted than deleted work.
    private static func checkForgettable(_ repository: RepositoryDescriptor, _ state: CatalogState) throws {
        guard repository.kind == .worktree, let parent = repository.parentId.flatMap({ state.repositories[$0] }) else {
            throw ServiceError(.badRequest, "“\(repository.name)” isn't a worktree; remove the repository instead")
        }
        guard parent.directory.isDirectory else {
            throw ServiceError(.badRequest, "The folder of “\(parent.name)”, the worktree's repository, is missing too; Tab keeps the worktree until it is back")
        }
        guard isGone(repository) else {
            throw ServiceError(.badRequest, "The folder of worktree “\(repository.name)” is still there; remove the worktree to delete it")
        }
    }

    /// Whether a worktree's folder is gone: deleted, or no longer a linked
    /// worktree because its `.git` file went with `git worktree remove`.
    /// A folder that can't be read is not taken for a deleted one.
    static func isGone(_ repository: RepositoryDescriptor) -> Bool {
        guard repository.kind == .worktree else { return false }
        func absent(_ path: String) -> Bool {
            var info = stat()
            return lstat(path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
        }
        let directory = repository.directory.rawValue
        return absent(directory) || (repository.directory.isDirectory && absent(directory + "/.git"))
    }

    /// A worktree whose folder is gone while its parent's remains, and that
    /// has no sessions or saved output.
    private static func canPrune(_ id: RepositoryId, _ state: CatalogState) -> Bool {
        guard let repository = state.repositories[id], !state.deleting.contains(id),
              (try? checkForgettable(repository, state)) != nil else { return false }
        return !state.sessions.values.contains { $0.info.repository == id }
    }

    func deleting() -> [RepositoryId] {
        read { $0.deleting.sorted() }
    }

    /// Removes the repositories being deleted, once they own no sessions.
    func finishDeletions() throws {
        try update { state in
            for id in state.deleting {
                guard !state.sessions.values.contains(where: { $0.info.repository == id }) else {
                    throw ServiceError(.persistenceFailed, "A removed repository still has sessions")
                }
                state.repositories[id] = nil
            }
            state.deleting = []
        }
    }

    /// Adds a worktree repository a worktree action made or registered.
    func addWorktree(_ repository: RepositoryDescriptor) throws {
        do {
            try repository.validate()
        } catch {
            throw ServiceError(.badRequest, "The worktree repository is not valid")
        }
        guard repository.kind == .worktree, repository.parentId != nil, !repository.home else {
            throw ServiceError(.badRequest, "A worktree repository needs a parent")
        }
        try update { state in
            guard state.repositories[repository.id] == nil else { throw ServiceError(.badRequest, "The repository already exists") }
            guard state.repositories.count < Limits.maxRepositories else {
                throw ServiceError(.badRequest, "The repository catalog is full")
            }
            if let parent = repository.parentId, state.deleting.contains(parent) { throw ServiceError.unknownRepository(parent) }
            try state.validateParent(repository)
            state.repositories[repository.id] = repository
        }
    }

    func children(of parent: RepositoryId) -> [RepositoryDescriptor] {
        repositories().filter { $0.parentId == parent }
    }

    /// Worktree repositories of `parent` whose folder is gone and that have no
    /// sessions or saved output.
    func prunableWorktrees(of parent: RepositoryId) -> [RepositoryId] {
        read { state in
            state.repositories.values.filter { $0.parentId == parent && Self.canPrune($0.id, state) }.map(\.id)
        }
    }

    func prune(_ ids: [RepositoryId]) throws {
        guard !ids.isEmpty else { return }
        try update { state in
            for id in ids where Self.canPrune(id, state) { state.repositories[id] = nil }
        }
    }

    // MARK: Sessions

    func sessions(of repository: RepositoryId) -> [SessionId] {
        read { state in state.sessions.values.filter { $0.info.repository == repository }.map(\.info.id).sorted() }
    }

    func record(_ session: SessionId) -> SessionRecord? {
        read { state in state.discarding.contains(session) ? nil : state.sessions[session] }
    }

    /// The session an earlier `createSession` with `operation` made, if any.
    func creation(_ operation: OperationId, repository: RepositoryId, directory: ServerPath) throws -> SessionInfo? {
        try read { state in
            if state.cancelled.contains(operation) {
                throw ServiceError(.badRequest, "The session creation was cancelled")
            }
            guard let receipt = state.creations.first(where: { $0.operation == operation }) else { return nil }
            guard receipt.info.repository == repository, receipt.info.directory == directory else {
                throw ServiceError(.badRequest, "The operation was already used for another session")
            }
            if let error = receipt.error { throw ServiceError(error.code, error.message) }
            return receipt.info
        }
    }

    func reserve(_ operation: OperationId, _ info: SessionInfo) throws {
        try update { state in
            guard state.repositories[info.repository] != nil, !state.deleting.contains(info.repository) else {
                throw ServiceError.unknownRepository(info.repository)
            }
            guard state.sessions[info.id] == nil else { throw ServiceError(.badRequest, "The session already exists") }
            state.sessions[info.id] = SessionRecord(info: info, status: .starting)
            state.remember(CreationReceipt(operation: operation, info: info), in: \.creations)
        }
    }

    func failCreation(_ operation: OperationId, _ error: Error) {
        _ = try? update { state in
            guard let index = state.creations.firstIndex(where: { $0.operation == operation }) else { return }
            state.creations[index].error = errorReply(error)
            state.sessions[state.creations[index].info.id] = nil
        }
    }

    func setLive(_ session: SessionId) throws {
        try update { state in
            guard state.sessions[session]?.status == .starting else { return }
            state.sessions[session]?.status = .live
        }
    }

    /// A session's program ended; its output is kept when it was saved.
    func recordExit(_ session: SessionId, saved: Bool) {
        do {
            try update { state in
                guard state.sessions[session] != nil else { return }
                state.sessions[session]?.status = saved ? .ended : .unavailable
                state.sessions[session]?.endedAt = Clock.now()
            }
        } catch {
            ServerLog.error("session \(session) exit not recorded: \(error)")
        }
    }

    /// Marks an operation cancelled; returns the session it already created.
    func cancelCreation(_ operation: OperationId) throws -> SessionId? {
        try update { state in
            if !state.cancelled.contains(operation) { state.remember(operation, in: \.cancelled) }
            return state.creations.first { $0.operation == operation && $0.error == nil }?.info.id
        }
    }

    func closeReceipt(_ operation: OperationId, session: SessionId) throws -> Bool? {
        try read { state in
            guard let receipt = state.closes.first(where: { $0.operation == operation }) else { return nil }
            guard receipt.session == session else {
                throw ServiceError(.badRequest, "The operation was already used for another session")
            }
            return receipt.discard
        }
    }

    func recordClose(_ operation: OperationId, session: SessionId, discard: Bool) throws {
        try update { state in
            state.remember(CloseReceipt(operation: operation, session: session, discard: discard), in: \.closes)
            if discard { state.discarding.insert(session) }
        }
    }

    func beginDiscard(_ session: SessionId) throws {
        try update { state in state.discarding.insert(session) }
    }

    func finishDiscard(_ session: SessionId) throws {
        try update { state in
            state.sessions[session] = nil
            state.discarding.remove(session)
        }
    }

    func discarding() -> [SessionId] {
        read { $0.discarding.sorted() }
    }

    func isDiscarding(_ session: SessionId) -> Bool {
        read { $0.discarding.contains(session) }
    }

    /// Ended sessions older than the retention period at `now`.
    func expiredSessions(now: UInt64) -> [SessionId] {
        read { state in
            state.sessions.values.filter { record in
                (record.status == .ended || record.status == .unavailable)
                    && record.endedAt.map { now >= $0 && now - $0 >= Self.retentionSeconds } == true
            }.map(\.info.id)
        }
    }

    func listRepository(_ repository: RepositoryId, after: SessionId?, revision: UInt64?) throws -> RepositorySessions {
        try read { state in
            try Self.check(revision, state)
            guard state.repositories[repository] != nil, !state.deleting.contains(repository) else {
                throw ServiceError.unknownRepository(repository)
            }
            let records = state.sessions.values
                .filter { record in record.info.repository == repository && !state.discarding.contains(record.info.id)
                    && (after.map { record.info.id > $0 } ?? true) }
                .sorted { $0.info.id < $1.info.id }
            let page = records.prefix(Limits.catalogPageSize).map { RepositorySession(info: $0.info, status: $0.status) }
            return RepositorySessions(revision: state.revision, sessions: Array(page),
                                      next: records.count > page.count ? page.last?.info.id : nil)
        }
    }

    private static func check(_ revision: UInt64?, _ state: CatalogState) throws {
        if let revision, revision != state.revision {
            throw ServiceError(.catalogChanged, "The catalog changed; read it again from the start")
        }
    }
}
