import Darwin
import Foundation
import TabProtocol

/// A reader-writer lock: Git reads of one repository overlap; changes wait
/// for them and exclude everything else.
final class ReadWriteLock: @unchecked Sendable {
    private var lock = pthread_rwlock_t()

    init() { pthread_rwlock_init(&lock, nil) }
    deinit { pthread_rwlock_destroy(&lock) }

    func reading<T>(_ body: () throws -> T) rethrows -> T {
        pthread_rwlock_rdlock(&lock)
        defer { pthread_rwlock_unlock(&lock) }
        return try body()
    }

    func writing<T>(_ body: () throws -> T) rethrows -> T {
        pthread_rwlock_wrlock(&lock)
        defer { pthread_rwlock_unlock(&lock) }
        return try body()
    }
}

/// One lock per key (a repository's shared `.git` folder, an operation id),
/// kept only while someone holds it.
final class LockTable<Key: Hashable, Lock: AnyObject>: @unchecked Sendable {
    private struct Weak { weak var lock: Lock? }
    private var locks: [Key: Weak] = [:]
    private let mutex = NSLock()
    private let make: () -> Lock

    init(_ make: @escaping () -> Lock) {
        self.make = make
    }

    func lock(for key: Key) -> Lock {
        mutex.lock()
        defer { mutex.unlock() }
        if let lock = locks[key]?.lock { return lock }
        locks = locks.filter { $0.value.lock != nil }
        let lock = make()
        locks[key] = Weak(lock: lock)
        return lock
    }
}

/// Repositories and folders with a worktree action in progress.
final class WorktreeOperations: WorktreeOperationGuard, @unchecked Sendable {
    private var repositories: [RepositoryId: Int] = [:]
    private var removals: [String] = []
    private let mutex = NSLock()

    /// Holds `repositories` (and a folder being removed) for the duration of `body`.
    func reserve<T>(_ repositories: [RepositoryId], removal: String?, _ body: () throws -> T) throws -> T {
        let unique = Array(Set(repositories))
        mutex.lock()
        if unique.contains(where: { self.repositories[$0] != nil }) {
            mutex.unlock()
            throw gitError("Repository has an active worktree operation; retry when it completes")
        }
        for repository in unique { self.repositories[repository] = 1 }
        if let removal { removals.append(removal) }
        mutex.unlock()
        defer {
            mutex.lock()
            for repository in unique { self.repositories.removeValue(forKey: repository) }
            if let removal, let index = removals.firstIndex(of: removal) { removals.remove(at: index) }
            mutex.unlock()
        }
        return try body()
    }

    func checkMutation(of repositories: [RepositoryId]) throws {
        mutex.lock()
        defer { mutex.unlock() }
        if repositories.contains(where: { self.repositories[$0] != nil }) {
            throw gitError("Repository has an active worktree operation; retry when it completes")
        }
    }

    func checkSession(directory: String) throws {
        let directory = canonical(directory)
        mutex.lock()
        defer { mutex.unlock() }
        if removals.contains(where: { directory == $0 || directory.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) {
            throw gitError("Worktree is being removed")
        }
    }
}
