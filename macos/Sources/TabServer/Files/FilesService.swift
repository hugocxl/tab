import Foundation
import TabCore
import TabProtocol

/// File operations, file watches and search inside server repositories.
public final class FilesService: FilesServiceProtocol, @unchecked Sendable {
    /// Watches one client may hold at once.
    static let maxWatchesPerClient = 32
    static let watchDebounce: TimeInterval = 0.3

    private let repositories: RepositoryLocator
    private let events: ServiceEvents
    private let search: RepositorySearch
    private let state = NSLock()
    private var watches: [ClientId: [WatchKey: FileSystemWatcher]] = [:]
    private var locks: [String: WeakLock] = [:]

    public convenience init(repositories: RepositoryLocator, events: ServiceEvents) {
        self.init(repositories: repositories, events: events, lookup: .system)
    }

    init(repositories: RepositoryLocator, events: ServiceEvents, lookup: ExecutableLookup) {
        self.repositories = repositories
        self.events = events
        self.search = RepositorySearch(lookup: lookup)
    }

    deinit {
        for watcher in watches.values.flatMap(\.values) { watcher.stop() }
    }

    /// Without a say from the connection, a request may not stand a root in for its repository.
    public func handle(_ request: FilesRequest, client: ClientId) async throws -> FilesReply {
        try await handle(request, client: client, allowCustomRoot: false)
    }

    /// `allowCustomRoot` is the connection's say that the client may browse any
    /// folder: only the desktop app on this Mac, never an agent or a remote client.
    /// A root then stands in only for Home, whose files are the person's anyway.
    public func handle(_ request: FilesRequest, client: ClientId, allowCustomRoot: Bool) async throws -> FilesReply {
        try request.validate()
        let repositoryDirectory = try repositories.repositoryPath(request.repository)
        let directory: String
        if let root = request.root {
            guard allowCustomRoot, request.repository == repositories.homeRepository else {
                throw ServiceError(.unauthorized, "Only Home's Files panel on this Mac may open another folder")
            }
            directory = root.rawValue
        } else {
            directory = repositoryDirectory
        }
        let reply: FilesReply = try await runBlocking { [self] in
            try perform(request, directory: directory, client: client)
        }
        do {
            try reply.validate()
        } catch {
            throw ServiceError(.badRequest, "The result exceeds the protocol limits")
        }
        return reply
    }

    public func clientDisconnected(_ client: ClientId) {
        state.lock()
        let removed = watches.removeValue(forKey: client)
        state.unlock()
        removed?.values.forEach { $0.stop() }
    }

    private func perform(_ request: FilesRequest, directory: String, client: ClientId) throws -> FilesReply {
        switch request.action {
        case .watch:
            try watch(WatchKey(repository: request.repository, root: request.root), directory: directory, client: client)
            return .done
        case .unwatch:
            state.lock()
            let removed = watches[client]?.removeValue(forKey: WatchKey(repository: request.repository, root: request.root))
            state.unlock()
            removed?.stop()
            return .done
        case .searchFiles(let limit):
            let root = try RepositoryRoot(path: directory)
            return .fileList(try search.files(in: root.path, limit: Int(limit)))
        case .searchContent(let query):
            let root = try RepositoryRoot(path: directory)
            return .searchResults(try search.content(in: root.path, query: query))
        default:
            break
        }
        let root = try RepositoryRoot(path: directory)
        let lock = lock(for: root.path)
        switch request.action {
        case .list(let path):
            return try lock.reading { .entries(try root.list(path.rawValue, ignored: search.ignoredNames)) }
        case .read(let path):
            return try lock.reading { .content(try root.read(path.rawValue)) }
        case .readBytes(let path):
            return try lock.reading { .bytes(try root.readBytes(path.rawValue)) }
        case .readRange(let path, let offset, let length, let revision):
            return try lock.reading { .byteRange(try root.readRange(path.rawValue, offset: offset, length: length, expectedRevision: revision)) }
        case .stat(let path):
            return try lock.reading { .info(try root.info(root.resolve(path.rawValue))) }
        case .write(let path, let content, let createParents):
            return try lock.writing { .path(try root.write(path.rawValue, Data(content.utf8), createParents: createParents)) }
        case .writeBytes(let path, let bytes):
            return try lock.writing { .path(try root.write(path.rawValue, bytes)) }
        case .mkdir(let path):
            return try lock.writing { .path(try root.mkdir(path.rawValue)) }
        case .rename(let path, let name):
            return try lock.writing { .path(try root.rename(path.rawValue, to: name.rawValue)) }
        case .move(let paths, let into):
            return try lock.writing { .paths(try root.move(paths, into: into.rawValue)) }
        case .delete(let paths):
            return try lock.writing {
                try root.delete(paths)
                return .done
            }
        case .watch, .unwatch, .searchFiles, .searchContent:
            return .done
        }
    }

    private func watch(_ key: WatchKey, directory: String, client: ClientId) throws {
        let root = try RepositoryRoot(path: directory)
        state.lock()
        let count = watches[client]?.count ?? 0
        let replacing = watches[client]?[key] != nil
        state.unlock()
        if count >= Self.maxWatchesPerClient, !replacing {
            throw ServiceError(.badRequest, "Too many file watches")
        }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let events = self.events
        let watcher = try FileSystemWatcher(roots: [root.path], debounce: Self.watchDebounce, label: "tab.files.watch") {
            batch in
            var changes = Self.changes(batch, root: root.path, prefix: prefix)
            guard changes.rescan || !changes.paths.isEmpty else { return }
            changes.root = key.root
            events.send(.filesChanged(repository: key.repository, changes: changes), to: client)
        }
        state.lock()
        let previous = watches[client]?.updateValue(watcher, forKey: key)
        if previous == nil { watches[client, default: [:]][key] = watcher }
        state.unlock()
        previous?.stop()
    }

    /// Paths relative to the repository, without anything inside `.git`.
    static func changes(_ batch: FileSystemWatcher.Batch, root: String, prefix: String) -> FileChanges {
        var changes = FileChanges(rescan: batch.rescan)
        if changes.rescan { return changes }
        for path in batch.paths {
            let relative: String
            if path == root {
                relative = ""
            } else if path.hasPrefix(prefix) {
                relative = String(path.dropFirst(prefix.count))
            } else {
                continue
            }
            if relative.split(separator: "/").contains(".git") { continue }
            if relative.utf8.count > Limits.maxPathBytes {
                changes.merge(FileChanges(rescan: true))
            } else {
                changes.merge(FileChanges(paths: [ServerPath(relative)]))
            }
            if changes.rescan { break }
        }
        return changes
    }

    /// One reader-writer lock per repository folder: reads overlap, changes wait.
    private func lock(for path: String) -> ReadWriteLock {
        state.lock()
        defer { state.unlock() }
        locks = locks.filter { $0.value.lock != nil }
        if let lock = locks[path]?.lock { return lock }
        let lock = ReadWriteLock()
        locks[path] = WeakLock(lock: lock)
        return lock
    }
}

/// One watch of a client: a repository's folder, or a root standing in for it.
private struct WatchKey: Hashable {
    var repository: RepositoryId
    var root: ServerPath?
}

private struct WeakLock {
    weak var lock: ReadWriteLock?
}

