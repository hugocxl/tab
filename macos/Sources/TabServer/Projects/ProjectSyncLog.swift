import Foundation
import TabProtocol

/// The last states of the projects sent to clients, by cursor, so each client is told only what
/// changed since its own. States are compared as a whole rather than logged change by change:
/// a thread's step, an agent's edit on disk or a forgotten notification can't be missed.
final class ProjectSyncLog: @unchecked Sendable {
    /// Clients ask again within moments of a change, so few cursors are ever behind the last.
    static let limit = 16

    private let lock = NSLock()
    /// Tells this server's cursors from those of the one before it.
    private let instance: String
    private var counter = 0
    private var states: [ProjectSyncState] = []

    init(instance: UInt64) {
        self.instance = String(instance, radix: 16)
    }

    /// What changed between the state `cursor` names and `projects` and `threads` as they are now.
    func sync(since cursor: String?, projects: [ProjectSnapshot], threads: [ProjectId: [ProjectThread]]) -> ProjectSync {
        lock.withLock {
            let latest = states.last
            // What stayed the same shares the last state's memory.
            let projects = projects.map { snapshot in
                latest?.projects[snapshot.config.project].flatMap { $0.isSame(as: snapshot) ? $0 : nil } ?? snapshot
            }
            var current = ProjectSyncState(cursor: latest?.cursor ?? "", projects: projects, threads: threads)
            if latest != current {
                counter += 1
                current = ProjectSyncState(cursor: "\(instance)-\(counter)", projects: projects, threads: threads)
                states.append(current)
                if states.count > Self.limit { states.removeFirst() }
            }
            return current.changes(since: cursor.flatMap { cursor in states.last { $0.cursor == cursor } })
        }
    }
}
