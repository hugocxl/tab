import Foundation

/// What changed in a server's projects and their threads since a client last asked. A client
/// that sends the cursor of its last one gets only the projects and threads that differ, so
/// following a busy project costs what changed rather than everything the server keeps.
/// Adapted from T3 Code's thread list resume; see `THIRD_PARTY_NOTICES.md`.
public struct ProjectSync: Codable, Hashable, Sendable {
    /// One project's threads that are new or changed, and those gone.
    public struct Threads: Codable, Hashable, Sendable {
        public var project: ProjectId
        public var changed: [ProjectThread]
        public var removed: [SessionId]

        public init(project: ProjectId, changed: [ProjectThread], removed: [SessionId] = []) {
            self.project = project
            self.changed = changed
            self.removed = removed
        }

        public init(from decoder: Decoder) throws {
            let c = try TaggedDecoding(fields: decoder)
            project = try c("project")
            changed = try c("changed")
            removed = try c("removed")
        }
    }

    /// Sent back with the next request.
    public var cursor: String
    /// This is everything, in place of what the client has: it sent no cursor, or one the
    /// server no longer knows.
    public var full: Bool
    public var projects: [ProjectSnapshot]
    public var removed: [ProjectId]
    public var threads: [Threads]

    public init(cursor: String, full: Bool, projects: [ProjectSnapshot] = [], removed: [ProjectId] = [],
                threads: [Threads] = []) {
        self.cursor = cursor
        self.full = full
        self.projects = projects
        self.removed = removed
        self.threads = threads
    }

    public init(from decoder: Decoder) throws {
        let c = try TaggedDecoding(fields: decoder)
        cursor = try c("cursor")
        full = try c("full")
        projects = try c("projects")
        removed = try c("removed")
        threads = try c("threads")
    }

    /// Nothing changed since the client's cursor.
    public var isEmpty: Bool { !full && projects.isEmpty && removed.isEmpty && threads.isEmpty }

    static let maxCursor = 128

    func validate() throws(ErrorCode) {
        guard cursor.utf8.count <= Self.maxCursor, projects.count <= Limits.maxRepositories,
              threads.allSatisfy({ $0.changed.count <= Limits.maxSessionReferences }) else { throw .badRequest }
    }
}

/// A server's projects and their threads at one moment: what the server compares, and what a
/// client rebuilds from each `ProjectSync`. A client keeps it apart from what it shows, which
/// answers to its own requests also change, so each sync applies to exactly what the server
/// compared with.
public struct ProjectSyncState: Hashable, Sendable {
    /// The cursor this state came with; nil before the first sync.
    public private(set) var cursor: String?
    public private(set) var projects: [ProjectId: ProjectSnapshot] = [:]
    /// Each project's threads, newest first.
    public private(set) var threads: [ProjectId: [ProjectThread]] = [:]

    public init() {}

    public init(cursor: String, projects: [ProjectSnapshot], threads: [ProjectId: [ProjectThread]]) {
        self.cursor = cursor
        self.projects = Dictionary(projects.map { ($0.config.project, $0) }, uniquingKeysWith: { _, last in last })
        self.threads = threads
    }

    public mutating func apply(_ sync: ProjectSync) {
        if sync.full { self = ProjectSyncState() }
        cursor = sync.cursor
        for project in sync.removed {
            projects[project] = nil
            threads[project] = nil
        }
        for snapshot in sync.projects {
            projects[snapshot.config.project] = snapshot
            if threads[snapshot.config.project] == nil { threads[snapshot.config.project] = [] }
        }
        for change in sync.threads {
            let gone = Set(change.removed).union(change.changed.map(\.id))
            threads[change.project] = ((threads[change.project] ?? []).filter { !gone.contains($0.id) } + change.changed)
                .sorted(by: ProjectThread.newestFirst)
        }
    }

    /// What turns `earlier` into this state; everything when `earlier` is nil.
    public func changes(since earlier: ProjectSyncState?) -> ProjectSync {
        var sync = ProjectSync(cursor: cursor ?? "", full: earlier == nil)
        for (project, snapshot) in projects.sorted(by: { $0.key < $1.key }) {
            if earlier?.projects[project].map({ $0.isSame(as: snapshot) }) != true { sync.projects.append(snapshot) }
            let now = threads[project] ?? []
            let before = earlier?.threads[project] ?? []
            guard now != before else { continue }
            let known = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            let current = Set(now.map(\.id))
            sync.threads.append(.init(project: project, changed: now.filter { known[$0.id] != $0 },
                                      removed: before.map(\.id).filter { !current.contains($0) }))
        }
        sync.removed = (earlier?.projects.keys.filter { projects[$0] == nil } ?? []).sorted()
        return sync
    }
}

extension ProjectSnapshot {
    /// Whether both say the same of the project; `revision` counts every project's changes.
    public func isSame(as other: ProjectSnapshot) -> Bool {
        var other = other
        other.revision = revision
        return self == other
    }
}

extension ProjectThread {
    /// The order threads are listed in, the same on the server and in every client.
    public static func newestFirst(_ a: ProjectThread, _ b: ProjectThread) -> Bool {
        let (first, second) = (a.updatedAt ?? a.createdAt ?? .distantPast, b.updatedAt ?? b.createdAt ?? .distantPast)
        return first == second ? a.id < b.id : first > second
    }
}
