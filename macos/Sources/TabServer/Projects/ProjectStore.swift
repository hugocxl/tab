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
        (try? withFolder(project, nil) { Self.regularSize($0, Self.configName) != nil }) ?? false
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
            var info = stat()
            guard lstat(folder.path, &info) != 0 else {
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
                try withFolder(config.project, nil) { fd in
                    try Self.write(Data(), in: fd, name: ProjectFile.mainMemory)
                }
                try save(config)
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
            try save(config)
            return config
        }
    }

    /// Deletes the project's folder and everything in it.
    func remove(_ project: ProjectId) throws {
        stopWatching(project)
        try mutate {
            let folder = folder(project)
            var info = stat()
            guard lstat(folder.path, &info) == 0 else { return }
            do { try FileManager.default.removeItem(at: folder) } catch { throw failed(error) }
        }
    }

    /// The project as it is on disk now.
    func snapshot(_ project: ProjectId) throws -> ProjectSnapshot {
        try lock.withLock {
            let config = try readConfig(project)
            return try withFolder(project, nil) { fd in
                let memoryData = (try? Self.read(fd, ProjectFile.mainMemory, limit: ProjectConfig.maxMemory)) ?? Data()
                let memoryFiles = (try? withFolder(project, Self.memoryFolder) { Self.list($0, kind: .memory) }) ?? []
                let contextFiles = (try? withFolder(project, Self.filesFolder) { Self.list($0, kind: .contextFile) }) ?? []
                let loose = [ProjectFile.mainMemory, Self.instructionsName, Self.configName]
                    .compactMap { Self.regularSize(fd, $0) }.reduce(0, +)
                let total = (memoryFiles + contextFiles).reduce(loose) { $0 + $1.size }
                return ProjectSnapshot(revision: currentRevision, config: config,
                                       memory: String(decoding: memoryData, as: UTF8.self),
                                       memoryFiles: memoryFiles, contextFiles: contextFiles, totalBytes: total)
            }
        }
    }

    // MARK: Files

    /// A memory or context file's bytes, at most `Limits.maxFileBytes`.
    func read(_ project: ProjectId, kind: ProjectFile.Kind, name: String) throws -> Data {
        let place = try location(kind: kind, name: name)
        return try lock.withLock {
            _ = try readConfig(project)
            return try withFolder(project, place.folder) { try Self.read($0, name, limit: Limits.maxFileBytes) }
        }
    }

    /// Replaces `MEMORY.md` or a file in `memory/`.
    func writeMemory(_ project: ProjectId, name: String, content: String) throws {
        guard content.utf8.count <= ProjectConfig.maxMemory else {
            throw ServiceError(.badRequest, "Memory files hold at most \(ProjectConfig.maxMemory) bytes")
        }
        let url = try fileURL(project, kind: .memory, name: name)
        let place = try location(kind: .memory, name: name)
        try mutate(writing: watchedTargets(url)) {
            _ = try readConfig(project)
            try withFolder(project, place.folder) { fd in
                try Self.refuseLink(fd, name)
                try Self.write(Data(content.utf8), in: fd, name: name)
            }
        }
    }

    /// Atomically appends `content` to `MEMORY.md` or a file in `memory/` under the store lock.
    func appendMemory(_ project: ProjectId, name: String, content: String) throws {
        let url = try fileURL(project, kind: .memory, name: name)
        let place = try location(kind: .memory, name: name)
        try mutate(writing: watchedTargets(url)) {
            _ = try readConfig(project)
            try withFolder(project, place.folder) { fd in
                try Self.refuseLink(fd, name)
                let existing = (try? Self.read(fd, name, limit: ProjectConfig.maxMemory)).map {
                    String(decoding: $0, as: UTF8.self)
                } ?? ""
                let separator = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
                let combined = existing + separator + content
                guard combined.utf8.count <= ProjectConfig.maxMemory else {
                    throw ServiceError(.badRequest, "Memory files hold at most \(ProjectConfig.maxMemory) bytes")
                }
                try Self.write(Data(combined.utf8), in: fd, name: name)
            }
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
            try withFolder(project, Self.filesFolder) { fd in
                try Self.refuseLink(fd, name)
                try Self.write(data, in: fd, name: name)
            }
        }
    }

    /// Moves `source`, a finished upload, into `files/` as `name`, replacing a file of that name.
    func importContextFile(_ project: ProjectId, from source: URL, name: String) throws {
        let url = try fileURL(project, kind: .contextFile, name: name)
        try mutate(writing: watchedTargets(url)) {
            _ = try readConfig(project)
            try withFolder(project, Self.filesFolder) { fd in
                try Self.refuseLink(fd, name)
                let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard input >= 0 else { throw ServiceError(.badPath, "The upload is not a file") }
                defer { close(input) }
                var info = stat()
                guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                    throw ServiceError(.badPath, "The upload is not a file")
                }
                if renameat(AT_FDCWD, source.path, fd, name) == 0 {
                    // Make sure the file that moved is the one checked, not one swapped in meanwhile.
                    var moved = stat()
                    if fstatat(fd, name, &moved, AT_SYMLINK_NOFOLLOW) != 0
                        || moved.st_dev != info.st_dev || moved.st_ino != info.st_ino {
                        unlinkat(fd, name, 0)
                        throw ServiceError(.badPath, "The upload changed while it was added")
                    }
                    _ = fsync(fd)
                    return
                }
                guard errno == EXDEV else { throw Self.posixFailure("add the upload") }
                // Another volume: copy the checked file's bytes, then drop the upload.
                try Self.write(in: fd, name: name) { output in try Self.copy(from: input, to: output) }
                unlink(source.path)
            }
        }
    }

    /// Deletes a context file or a file in `memory/`; for `MEMORY.md`, empties it.
    func delete(_ project: ProjectId, kind: ProjectFile.Kind, name: String) throws {
        let url = try fileURL(project, kind: kind, name: name)
        let place = try location(kind: kind, name: name)
        try mutate(writing: watchedTargets(url)) {
            _ = try readConfig(project)
            try withFolder(project, place.folder) { fd in
                try Self.refuseLink(fd, name)
                if kind == .memory, name == ProjectFile.mainMemory {
                    try Self.write(Data(), in: fd, name: name)
                    return
                }
                guard Self.regularSize(fd, name) != nil else {
                    throw ServiceError(.badPath, "There is no file \(name)")
                }
                guard unlinkat(fd, name, 0) == 0 else { throw Self.posixFailure("delete \(name)") }
                _ = fsync(fd)
            }
        }
    }

    /// Where a file of the project is. Names are checked again here, whatever the request
    /// checked, so no name reaches outside the project's folder.
    func fileURL(_ project: ProjectId, kind: ProjectFile.Kind, name: String) throws -> URL {
        let place = try location(kind: kind, name: name)
        let folder = folder(project)
        let parent = place.folder.map { folder.appendingPathComponent($0, isDirectory: true) } ?? folder
        return parent.appendingPathComponent(name)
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
        let (data, instructions): (Data, Data?)
        do {
            (data, instructions) = try withFolder(project, nil) { fd in
                (try Self.read(fd, Self.configName, limit: 1024 * 1024),
                 try? Self.read(fd, Self.instructionsName, limit: ProjectConfig.maxInstructions * 4, prefix: true))
            }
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
        if let instructions {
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

    private func save(_ config: ProjectConfig) throws {
        do {
            let encoded = try WireJSON.encode(config)
            try withFolder(config.project, nil) { fd in
                try Self.write(encoded, in: fd, name: Self.configName)
                try Self.write(Data(config.instructions.utf8), in: fd, name: Self.instructionsName)
            }
        } catch let error as ServiceError {
            throw error
        } catch {
            throw failed(error)
        }
    }

    /// The folder inside the project (`nil` for the project's own folder) and the checked name.
    private func location(kind: ProjectFile.Kind, name: String) throws -> (folder: String?, name: String) {
        do {
            try ProjectFile.validateName(name)
        } catch {
            throw ServiceError(.badPath, "\(name) is not a plain file name")
        }
        return switch kind {
        case .memory where name == ProjectFile.mainMemory: (nil, name)
        case .memory: (Self.memoryFolder, name)
        case .contextFile: (Self.filesFolder, name)
        }
    }

    /// Runs `body` with the project's folder, or its `sub` folder, open. Each step is opened
    /// with `O_NOFOLLOW` from the one before, so a link an agent leaves in place of the
    /// project's folder, `memory/` or `files/` (even one swapped in meanwhile) never leads
    /// outside the project.
    private func withFolder<T>(_ project: ProjectId, _ sub: String?, _ body: (Int32) throws -> T) throws -> T {
        let base = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard base >= 0 else { throw ServiceError.unknownRepository(project) }
        defer { close(base) }
        let folder = openat(base, project.description, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw ServiceError.unknownRepository(project) }
        defer { close(folder) }
        guard let sub else { return try body(folder) }
        let inner = openat(folder, sub, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard inner >= 0 else { throw ServiceError(.badPath, "\(sub)/ is not a folder of the project") }
        defer { close(inner) }
        return try body(inner)
    }

    /// The plain files in the open folder `fd`, by name; links, folders and hidden files are left out.
    private static func list(_ fd: Int32, kind: ProjectFile.Kind) -> [ProjectFile] {
        let copy = dup(fd)
        guard copy >= 0 else { return [] }
        guard let dir = fdopendir(copy) else {
            close(copy)
            return []
        }
        defer { closedir(dir) }
        var files: [ProjectFile] = []
        while let entry = readdir(dir) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            guard (try? ProjectFile.validateName(name)) != nil else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            files.append(ProjectFile(name: name, size: UInt64(max(0, info.st_size)), modifiedAt: modified, kind: kind))
        }
        return files.sorted { $0.name < $1.name }
    }

    /// The size of a plain file `name` in the open folder `fd` that isn't a link, or nil.
    private static func regularSize(_ fd: Int32, _ name: String) -> UInt64? {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return UInt64(max(0, info.st_size))
    }

    private static func refuseLink(_ fd: Int32, _ name: String) throws {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        if info.st_mode & S_IFMT == S_IFLNK { throw ServiceError(.badPath, "\(name) is a link") }
        if info.st_mode & S_IFMT != S_IFREG { throw ServiceError(.badPath, "\(name) is not a plain file") }
    }

    /// The bytes of the plain file `name` in the open folder `fd`, never through a link. Past
    /// `limit` bytes it fails, or with `prefix` returns only the first `limit`.
    private static func read(_ fd: Int32, _ name: String, limit: Int, prefix: Bool = false) throws -> Data {
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw ServiceError(.badPath, "There is no file \(name)") }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw ServiceError(.badPath, "There is no file \(name)")
        }
        if !prefix, info.st_size > limit {
            throw ServiceError(.badRequest, "\(name) is too large to read here")
        }
        // One byte past the limit tells a file that grew since `fstat` apart.
        let cap = prefix ? limit : limit + 1
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count < cap {
            let want = min(buffer.count, cap - data.count)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, want) }
            if count < 0 {
                if errno == EINTR { continue }
                throw posixFailure("read \(name)")
            }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        if !prefix, data.count > limit { throw ServiceError(.badRequest, "\(name) is too large to read here") }
        return data
    }

    /// Replaces `name` in the open folder `fd` with `data`, durably.
    private static func write(_ data: Data, in fd: Int32, name: String) throws {
        try write(in: fd, name: name) { output in
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let count = Darwin.write(output, raw.baseAddress! + offset, raw.count - offset)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw posixFailure("write \(name)")
                    }
                    offset += count
                }
            }
        }
    }

    /// Writes a new file with `fill` beside `name` in the open folder `fd`, then renames it over
    /// `name`: a link at `name` is replaced, never followed.
    private static func write(in fd: Int32, name: String, _ fill: (Int32) throws -> Void) throws {
        let temporary = ".tab-\(UUID().uuidString).tmp"
        let output = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard output >= 0 else { throw posixFailure("write \(name)") }
        do {
            try fill(output)
            guard fsync(output) == 0 else { throw posixFailure("write \(name)") }
            close(output)
            guard renameat(fd, temporary, fd, name) == 0 else { throw posixFailure("write \(name)") }
        } catch {
            close(output)
            unlinkat(fd, temporary, 0)
            throw error
        }
        _ = fsync(fd)
    }

    private static func copy(from input: Int32, to output: Int32) throws {
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(input, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw posixFailure("read the upload")
            }
            if count == 0 { return }
            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes { Darwin.write(output, $0.baseAddress! + offset, count - offset) }
                if written < 0 {
                    if errno == EINTR { continue }
                    throw posixFailure("copy the upload")
                }
                offset += written
            }
        }
    }

    private static func posixFailure(_ action: String) -> ServiceError {
        ServiceError(.persistenceFailed, "The project's files can't \(action): \(String(cString: strerror(errno)))")
    }

    private func failed(_ error: Error) -> ServiceError {
        if let error = error as? ServiceError { return error }
        return ServiceError(.persistenceFailed, "The project's files can't be changed: \(error.localizedDescription)")
    }
}
