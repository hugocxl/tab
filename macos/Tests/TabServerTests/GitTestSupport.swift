import Foundation
import TabCore
import XCTest
@testable import TabServer
import TabProtocol

/// A catalog in memory for Git service tests.
final class GitTestCatalog: WorktreeCatalog, @unchecked Sendable {
    private let lock = NSLock()
    private var repositories: [RepositoryId: RepositoryDescriptor] = [:]
    private(set) var endedSessions: [(RepositoryId, String)] = []
    let homeRepository = RepositoryId()
    /// Makes `addWorktreeRepository` fail, as a full disk would.
    var failsAddingWorktrees = false

    func add(_ repository: RepositoryDescriptor) {
        lock.lock()
        defer { lock.unlock() }
        repositories[repository.id] = repository
    }

    func repositoryPath(_ id: RepositoryId) throws -> String {
        try repository(id).directory.rawValue
    }

    func repository(_ id: RepositoryId) throws -> RepositoryDescriptor {
        lock.lock()
        defer { lock.unlock() }
        guard let repository = repositories[id] else { throw ErrorCode.unknownRepository }
        return repository
    }

    func contains(_ id: RepositoryId) -> Bool {
        (try? repository(id)) != nil
    }

    func children(of parent: RepositoryId) -> [RepositoryDescriptor] {
        lock.lock()
        defer { lock.unlock() }
        return repositories.values.filter { $0.parentId == parent }
    }

    func addWorktreeRepository(_ repository: RepositoryDescriptor) throws {
        lock.lock()
        defer { lock.unlock() }
        if failsAddingWorktrees { throw ServiceError(.badRequest, "Catalog refused the worktree") }
        if let existing = repositories[repository.id], existing != repository {
            throw ServiceError(.badRequest, "Worktree identity already exists")
        }
        repositories[repository.id] = repository
    }

    func endSessions(repository: RepositoryId, directory: String) throws {
        lock.lock()
        defer { lock.unlock() }
        endedSessions.append((repository, directory))
    }

    func removeWorktreeRepository(_ repository: RepositoryId) throws {
        lock.lock()
        defer { lock.unlock() }
        repositories.removeValue(forKey: repository)
    }
}

/// Records events sent by services.
final class GitTestEvents: ServiceEvents, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var sent: [(EventBody, ClientId)] = []
    var onSend: ((EventBody, ClientId) -> Void)?

    private var broadcastEvents: [EventBody] = []

    /// What was broadcast to every client, in order.
    var broadcasts: [EventBody] {
        lock.lock()
        defer { lock.unlock() }
        return broadcastEvents
    }

    func broadcast(_ event: EventBody) {
        lock.lock()
        broadcastEvents.append(event)
        lock.unlock()
    }

    func send(_ event: EventBody, to client: ClientId) {
        lock.lock()
        sent.append((event, client))
        let callback = onSend
        lock.unlock()
        callback?(event, client)
    }
}

enum GitTestError: Error { case failed(String) }

/// A temporary repository registered as a repository of a Git service.
final class GitTestRepo {
    let path: String
    let catalog: GitTestCatalog
    let events = GitTestEvents()
    let service: GitService
    let repository: RepositoryId
    let client = ClientId()

    init(commit: Bool, catalog: GitTestCatalog = GitTestCatalog(), lookup: ExecutableLookup = .system) throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tab-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        path = canonical(base.path)
        self.catalog = catalog
        service = GitService(repositories: catalog, events: events, lookup: lookup,
                             commands: BranchCommandRunner(userFile: URL(fileURLWithPath: path + "/user-settings.json")))
        repository = RepositoryId()
        catalog.add(RepositoryDescriptor(id: repository, directory: ServerPath(path), name: "Test"))
        try Self.initialize(path)
        if commit { try run("commit", "--allow-empty", "-m", "initial") }
    }

    static func initialize(_ path: String) throws {
        try git(path, "init", "-b", "main")
        try git(path, "config", "user.name", "Test")
        try git(path, "config", "user.email", "test@example.invalid")
        try git(path, "config", "commit.gpgsign", "false")
        try git(path, "config", "tag.gpgsign", "false")
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Runs `git` in `directory` for test setup, returning standard output.
    @discardableResult
    static func git(_ directory: String, _ arguments: String...) throws -> String {
        try gitArguments(directory, arguments)
    }

    @discardableResult
    static func gitArguments(_ directory: String, _ arguments: [String]) throws -> String {
        let output = try ProcessRunner.run(GitCommand().git, arguments, directory: directory,
                                           environment: GitCommand.environment(), timeout: 30)
        guard output.succeeded else { throw GitTestError.failed(output.stderrText) }
        return output.stdoutText
    }

    @discardableResult
    func run(_ arguments: String...) throws -> String {
        try Self.gitArguments(path, arguments)
    }

    func git(_ action: GitAction, repository: RepositoryId? = nil) throws -> GitReply {
        let request = GitRequest(repository: repository ?? self.repository, action: action)
        try request.validate()
        return try service.perform(request, client: client)
    }

    func summary() throws -> GitSummary {
        guard case .summary(let summary?) = try git(.summary) else { throw GitTestError.failed("no summary") }
        return summary
    }

    @discardableResult
    func commit(_ message: String) throws -> String {
        guard case .commit(let hash) = try git(.commit(message: message, stageAll: true, amend: false)) else {
            throw GitTestError.failed("no commit")
        }
        return hash
    }

    func write(_ relative: String, _ text: String) throws {
        let url = URL(fileURLWithPath: path).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func read(_ relative: String) throws -> String {
        try String(contentsOfFile: (path as NSString).appendingPathComponent(relative), encoding: .utf8)
    }

    func exists(_ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(relative))
    }

    /// A bare repository inside `.git` added as `origin`.
    @discardableResult
    func addRemote() throws -> String {
        let remote = path + "/.git/test-remote.git"
        try FileManager.default.createDirectory(atPath: remote, withIntermediateDirectories: true)
        try Self.git(remote, "init", "--bare", "-b", "main")
        try run("remote", "add", "origin", remote)
        return remote
    }

    func porcelain() throws -> String {
        try run("status", "--porcelain=v1", "-z", "--untracked-files=all")
    }

    func errorMessage(_ body: () throws -> Any) -> String {
        do {
            _ = try body()
            return ""
        } catch let error as ServiceError {
            return error.message
        } catch {
            return "\(error)"
        }
    }
}

func makeExecutable(_ path: String, _ script: String) throws {
    try Data(script.utf8).write(to: URL(fileURLWithPath: path))
    chmod(path, 0o755)
}
