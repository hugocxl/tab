import Foundation
import TabCore
import TabProtocol

/// The folders of projects, one per project under `<root>/<project-id>/`:
///
/// - `project.json`: the project's `ProjectConfig`.
/// - `INSTRUCTIONS.md`: its instructions, which win over the copy in `project.json`.
/// - `MEMORY.md` and `memory/`: what its agents remember between conversations.
/// - `files/`: context files every agent in it may read.
///
/// Agents work in the folder and may change any of these on disk, so snapshots read them
/// again every time. Every change made here raises `revision` and reports it to `onChange`.
final class ProjectStore: @unchecked Sendable {
    let root: URL
    /// Hears the new revision after every change made through the store.
    var onChange: (@Sendable (UInt64) -> Void)?

    private let lock = NSLock()
    /// Starts from the clock so it keeps growing across server restarts.
    private var currentRevision = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
    /// Watches each project's folder so direct edits by agents on disk raise `revision`.
    private var watchers: [ProjectId: AgentPathWatcher] = [:]
    /// When the store last wrote each watched path, so the watcher skips only the changes the
    /// store made itself (already reported) and never an agent's edit that lands alongside.
    private var lastStoreWriteAt: [String: Date] = [:]
    /// How long after its own write the store takes a watched path's change as its own.
    static let ownWriteWindow: TimeInterval = 0.5

    static let configName = "project.json"
    static let instructionsName = "INSTRUCTIONS.md"
    static let memoryFolder = "memory"
    static let filesFolder = "files"

    init(root: URL) {
        self.root = root
    }

    deinit {
        let active = lock.withLock {
            let values = Array(watchers.values)
            watchers = [:]
            return values
        }
        for watcher in active { watcher.cancel() }
    }

    /// Starts watching `project`'s folder on disk for direct agent edits.
    func startWatching(_ project: ProjectId) {
        let paths = watchedPaths(project)
        let shouldStart = lock.withLock { watchers[project] == nil }
        guard shouldStart else { return }
        let watcher = AgentPathWatcher(paths: paths, delay: .milliseconds(300)) { [weak self] changedPaths in
            guard let self else { return }
            let revision: UInt64? = self.lock.withLock {
                guard self.watchers[project] != nil else { return nil }
                let now = Date()
                let ownWrites = !changedPaths.isEmpty && changedPaths.allSatisfy { path in
                    self.lastStoreWriteAt[Self.watchKey(path)].map { now.timeIntervalSince($0) < Self.ownWriteWindow } ?? false
                }
                if ownWrites { return nil }
                self.currentRevision += 1
                return self.currentRevision
            }
            if let revision { self.onChange?(revision) }
        }
        let replaced = lock.withLock { () -> AgentPathWatcher? in
            if watchers[project] != nil { return watcher }
            watchers[project] = watcher
            return nil
        }
        replaced?.cancel()
    }

    /// Stops watching `project`'s folder on disk.
    func stopWatching(_ project: ProjectId) {
        let removed = lock.withLock { watchers.removeValue(forKey: project) }
        removed?.cancel()
    }

    /// Starts watching every project folder currently on disk.
    func startWatchingAll() {
        for project in projects() { startWatching(project) }
    }

    private func watchedPaths(_ project: ProjectId) -> [String] {
        let dir = folder(project)
        return [
            dir.appendingPathComponent(Self.instructionsName).path,
            dir.appendingPathComponent(ProjectFile.mainMemory).path,
            dir.appendingPathComponent(Self.memoryFolder, isDirectory: true).path,
            dir.appendingPathComponent(Self.filesFolder, isDirectory: true).path,
        ]
    }

    /// The key a watched path is tracked under, standardized as `AgentPathWatcher` reports it.
    private static func watchKey(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    /// The watched paths a write to `url` changes: the file itself and, for one inside
    /// `memory/` or `files/`, that folder.
    private func watchedTargets(_ url: URL) -> [URL] {
        let parent = url.deletingLastPathComponent()
        let name = parent.lastPathComponent
        return name == Self.memoryFolder || name == Self.filesFolder ? [url, parent] : [url]
    }

    var revision: UInt64 { lock.withLock { currentRevision } }

    // MARK: Projects

    func folder(_ project: ProjectId) -> URL {
        root.appendingPathComponent(project.description, isDirectory: true)
    }

    func exists(_ project: ProjectId) -> Bool {
        FileManager.default.fileExists(atPath: folder(project).appendingPathComponent(Self.configName).path)
    }

    /// The projects with a folder here, whether or not the catalog still has them.
    func projects() -> [RepositoryId] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap { RepositoryId(string: $0) }.filter(exists).sorted()
    }

    /// Makes the project's folder with its settings, empty memory and empty folders.
    @discardableResult
    func create(_ config: ProjectConfig) throws -> URL {
        let created = try mutate {
            let folder = folder(config.project)
            guard !FileManager.default.fileExists(atPath: folder.path) else {
                throw ServiceError(.badRequest, "The project's folder already exists")
            }
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                for name in [Self.memoryFolder, Self.filesFolder] {
                    try FileManager.default.createDirectory(at: folder.appendingPathComponent(name, isDirectory: true),
                                                            withIntermediateDirectories: false)
                }
                try write(Data(), to: folder.appendingPathComponent(ProjectFile.mainMemory))
                try save(config, in: folder)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw failed(error)
            }
            return folder
        }
        startWatching(config.project)
        return created
    }

    /// The project's settings, with the instructions as `INSTRUCTIONS.md` has them now.
    func config(_ project: ProjectId) throws -> ProjectConfig {
        try lock.withLock { try readConfig(project) }
    }

    /// Changes the project's settings and writes them back; returns them.
    @discardableResult
    func update(_ project: ProjectId, _ edit: (inout ProjectConfig) throws -> Void) throws -> ProjectConfig {
        try mutate(writing: [folder(project).appendingPathComponent(Self.configName),
                             folder(project).appendingPathComponent(Self.instructionsName)]) {
            var config = try readConfig(project)
            let before = config
            try edit(&config)
            config.project = project
            guard config != before else { return config }
            config.updatedAt = Date()
            try save(config, in: folder(project))
            return config
        }
    }

    /// Deletes the project's folder and everything in it.
    func remove(_ project: ProjectId) throws {
        stopWatching(project)
        try mutate {
            let folder = folder(project)
            guard FileManager.default.fileExists(atPath: folder.path) else { return }
            do { try FileManager.default.removeItem(at: folder) } catch { throw failed(error) }
        }
    }

    /// The project as it is on disk now.
    func snapshot(_ project: ProjectId) throws -> ProjectSnapshot {
        try lock.withLock {
            let config = try readConfig(project)
            let folder = folder(project)
            let memoryURL = folder.appendingPathComponent(ProjectFile.mainMemory)
            let memoryData = (try? readRegular(memoryURL, limit: ProjectConfig.maxMemory)) ?? Data()
            let memoryFiles = list(folder.appendingPathComponent(Self.memoryFolder, isDirectory: true), kind: .memory)
            let contextFiles = list(folder.appendingPathComponent(Self.filesFolder, isDirectory: true), kind: .contextFile)
            let loose = [memoryURL, folder.appendingPathComponent(Self.instructionsName),
                         folder.appendingPathComponent(Self.configName)].compactMap(regularSize).reduce(0, +)
            let total = (memoryFiles + contextFiles).reduce(loose) { $0 + $1.size }
            return ProjectSnapshot(revision: currentRevision, config: config,
                                   memory: String(decoding: memoryData, as: UTF8.self),
                                   memoryFiles: memoryFiles, contextFiles: contextFiles, totalBytes: total)
        }
    }

    // MARK: Files

    /// A memory or context file's bytes, at most `Limits.maxFileBytes`.
    func read(_ project: ProjectId, kind: ProjectFile.Kind, name: String) throws -> Data {
        try lock.withLock {
            _ = try readConfig(project)
            return try readRegular(try fileURL(project, kind: kind, name: name), limit: Limits.maxFileBytes)
        }
    }

    /// Replaces `MEMORY.md` or a file in `memory/`.
    func writeMemory(_ project: ProjectId, name: String, content: String) throws {
        guard content.utf8.count <= ProjectConfig.maxMemory else {
            throw ServiceError(.badRequest, "Memory files hold at most \(ProjectConfig.maxMemory) bytes")
        }
        let url = try fileURL(project, kind: .memory, name: name)
        try mutate(writing: watchedTargets(url)) {
            _ = try readConfig(project)
            try refuseLink(url)
            try write(Data(content.utf8), to: url)
        }
    }

    /// Atomically appends `content` to `MEMORY.md` or a file in `memory/` under the store lock.
    func appendMemory(_ project: ProjectId, name: String, content: String) throws {
        let url = try fileURL(project, kind: .memory, name: name)
        try mutate(writing: watchedTargets(url)) {
            _ = try readConfig(project)
            try refuseLink(url)
            let existing = (try? readRegular(url, limit: ProjectConfig.maxMemory)).map {
                String(decoding: $0, as: UTF8.self)
            } ?? ""
            let separator = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
            let combined = existing + separator + content
            guard combined.utf8.count <= ProjectConfig.maxMemory else {
                throw ServiceError(.badRequest, "Memory files hold at most \(ProjectConfig.maxMemory) bytes")
            }
            try write(Data(combined.utf8), to: url)
        }
    }

    /// Adds or replaces a context file in `files/`.
    func addContextFile(_ project: ProjectId, name: String, data: Data) throws {
        guard data.count <= Limits.maxFileBytes else {
            throw ServiceError(.badRequest, "Context files sent this way hold at most \(Limits.maxFileBytes) bytes")
        }
        let url = try fileURL(project, kind: .contextFile, name: name)
        try mutate(writing: watchedTargets(url)) {
            _ = try readConfig(project)
            try refuseLink(url)
            try write(data, to: url)
        }
    }

    /// Moves `source`, a finished upload, into `files/` as `name`, replacing a file of that name.
    func importContextFile(_ project: ProjectId, from source: URL, name: String) throws {
        let url = try fileURL(project, kind: .contextFile, name: name)
        try mutate(writing: watchedTargets(url)) {
            _ = try readConfig(project)
            try refuseLink(url)
            guard regularSize(source) != nil else { throw ServiceError(.badPath, "The upload is not a file") }
            do {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                try FileManager.default.moveItem(at: source, to: url)
            } catch {
                throw failed(error)
            }
        }
    }

    /// Deletes a context file or a file in `memory/`; for `MEMORY.md`, empties it.
    func delete(_ project: ProjectId, kind: ProjectFile.Kind, name: String) throws {
        let url = try fileURL(project, kind: kind, name: name)
        try mutate(writing: watchedTargets(url)) {
            _ = try readConfig(project)
            try refuseLink(url)
            if kind == .memory, name == ProjectFile.mainMemory {
                try write(Data(), to: url)
                return
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ServiceError(.badPath, "There is no file \(name)")
            }
            do { try FileManager.default.removeItem(at: url) } catch { throw failed(error) }
        }
    }

    /// Where a file of the project is. Names are checked again here, whatever the request
    /// checked, so no name reaches outside the project's folder.
    func fileURL(_ project: ProjectId, kind: ProjectFile.Kind, name: String) throws -> URL {
        do {
            try ProjectFile.validateName(name)
        } catch {
            throw ServiceError(.badPath, "\(name) is not a plain file name")
        }
        let folder = folder(project)
        let url: URL = switch kind {
        case .memory where name == ProjectFile.mainMemory: folder.appendingPathComponent(name)
        case .memory: folder.appendingPathComponent(Self.memoryFolder, isDirectory: true).appendingPathComponent(name)
        case .contextFile: folder.appendingPathComponent(Self.filesFolder, isDirectory: true).appendingPathComponent(name)
        }
        guard url.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/") else {
            throw ServiceError(.badPath, "\(name) is outside the project")
        }
        return url
    }

    /// Raises the revision for a change made elsewhere, such as a new thread, so clients read
    /// the project again.
    func touched() {
        do { try mutate {} } catch { ServerLog.error("projects revision not raised: \(error)") }
    }

    // MARK: Private

    /// Runs a change under the lock, then reports the new revision. `writing` names the
    /// watched paths the change writes, so the watcher doesn't report them again.
    private func mutate<T>(writing paths: [URL] = [], _ body: () throws -> T) throws -> T {
        let (value, revision) = try lock.withLock { () throws -> (T, UInt64) in
            let value = try body()
            currentRevision += 1
            if !paths.isEmpty {
                let now = Date()
                lastStoreWriteAt = lastStoreWriteAt.filter { now.timeIntervalSince($0.value) < Self.ownWriteWindow }
                for url in paths { lastStoreWriteAt[Self.watchKey(url.path)] = now }
            }
            return (value, currentRevision)
        }
        onChange?(revision)
        return value
    }

    /// Call under `lock`.
    private func readConfig(_ project: ProjectId) throws -> ProjectConfig {
        let folder = folder(project)
        let data: Data
        do {
            data = try readRegular(folder.appendingPathComponent(Self.configName), limit: 1024 * 1024)
        } catch {
            throw ServiceError.unknownRepository(project)
        }
        var config: ProjectConfig
        do {
            config = try WireJSON.decode(ProjectConfig.self, from: data)
        } catch {
            throw ServiceError(.persistenceFailed, "The project's settings can't be read")
        }
        config.project = project
        if let instructions = try? readPrefix(folder.appendingPathComponent(Self.instructionsName),
                                              limit: ProjectConfig.maxInstructions * 4) {
            config.instructions = Self.boundedInstructions(String(decoding: instructions, as: UTF8.self))
        }
        return config
    }

    /// `text` as `ProjectConfig` accepts it: no NULs, and cut on a scalar boundary to at
    /// most `ProjectConfig.maxInstructions` UTF-8 bytes, so an `INSTRUCTIONS.md` edited on
    /// disk never makes the settings invalid.
    static func boundedInstructions(_ text: String) -> String {
        let text = text.contains("\0") ? text.replacingOccurrences(of: "\0", with: "") : text
        return AgentSessions.utf8Prefix(text, bytes: ProjectConfig.maxInstructions)
    }

    private func save(_ config: ProjectConfig, in folder: URL) throws {
        do {
            try write(try WireJSON.encode(config), to: folder.appendingPathComponent(Self.configName))
            try write(Data(config.instructions.utf8), to: folder.appendingPathComponent(Self.instructionsName))
        } catch let error as ServiceError {
            throw error
        } catch {
            throw failed(error)
        }
    }

    private func write(_ data: Data, to url: URL) throws {
        do { try AtomicFile.write(data, to: url, permissions: 0o644) } catch { throw failed(error) }
    }

    /// The plain files in `folder`, by name; links, folders and hidden files are left out.
    private func list(_ folder: URL, kind: ProjectFile.Kind) -> [ProjectFile] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().compactMap { name in
            guard (try? ProjectFile.validateName(name)) != nil else { return nil }
            let url = folder.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                                                                 .contentModificationDateKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return ProjectFile(name: name, size: UInt64(max(0, values.fileSize ?? 0)),
                               modifiedAt: values.contentModificationDate, kind: kind)
        }
    }

    /// The size of a plain file that isn't a link, or nil.
    private func regularSize(_ url: URL) -> UInt64? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return UInt64(max(0, info.st_size))
    }

    private func refuseLink(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
            throw ServiceError(.badPath, "\(url.lastPathComponent) is a link")
        }
    }

    /// At most the first `limit` bytes of a plain file that isn't a link.
    private func readPrefix(_ url: URL, limit: Int) throws -> Data {
        guard regularSize(url) != nil else { throw ServiceError(.badPath, "There is no file \(url.lastPathComponent)") }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try handle.read(upToCount: limit) ?? Data()
        } catch {
            throw failed(error)
        }
    }

    private func readRegular(_ url: URL, limit: Int) throws -> Data {
        guard let size = regularSize(url) else { throw ServiceError(.badPath, "There is no file \(url.lastPathComponent)") }
        guard size <= UInt64(limit) else { throw ServiceError(.badRequest, "\(url.lastPathComponent) is too large to read here") }
        do { return try Data(contentsOf: url) } catch { throw failed(error) }
    }

    private func failed(_ error: Error) -> ServiceError {
        if let error = error as? ServiceError { return error }
        return ServiceError(.persistenceFailed, "The project's files can't be changed: \(error.localizedDescription)")
    }
}
