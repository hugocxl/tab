import Foundation

public enum ProjectStatus: Sendable {
    case available
    /// The folder is gone: the project can only be removed.
    case missing
}

/// A project as this app shows it: the server's description and tabs. Its
/// tabs are never saved with it: `state.json` keeps each server's tabs.
public struct Project: Codable, Equatable, Sendable, Identifiable {
    public var id: ProjectId
    public var home: Bool
    public var name: String
    public var createdAt: Date?
    public var serverId: ServerId
    public var directory: ServerPath
    public var kind: ProjectKind?
    public var parentId: ProjectId?
    /// The tabs shown, from its server; read from an old `state.json` only.
    public internal(set) var tabs: [Tab]
    /// Checked on disk for this computer's projects; never saved.
    public internal(set) var status: ProjectStatus = .available

    enum CodingKeys: String, CodingKey {
        case id, home, name, createdAt, serverId, directory, kind, parentId, tabs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(ProjectId.self, forKey: .id)
        home = try container.value(.home, false)
        name = try container.decode(String.self, forKey: .name)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        serverId = try container.decode(ServerId.self, forKey: .serverId)
        directory = try container.decode(ServerPath.self, forKey: .directory)
        kind = try container.decodeIfPresent(ProjectKind.self, forKey: .kind)
        parentId = try container.decodeIfPresent(ProjectId.self, forKey: .parentId)
        tabs = try container.value(.tabs, [SavedTab]()).compactMap(\.tab)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(home, forKey: .home)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
        try container.encode(serverId, forKey: .serverId)
        try container.encode(directory, forKey: .directory)
        try container.encodeIfPresent(kind, forKey: .kind)
        try container.encodeIfPresent(parentId, forKey: .parentId)
    }

    /// `server`'s project as `descriptor` describes it, with no tabs yet.
    init(server: ServerId, descriptor: ProjectDescriptor) {
        id = descriptor.id
        home = descriptor.home
        name = descriptor.name
        createdAt = Date()
        serverId = server
        directory = descriptor.directory
        kind = descriptor.kind
        parentId = descriptor.parentId
        tabs = []
        refreshStatus()
    }

    mutating func apply(_ descriptor: ProjectDescriptor) {
        id = descriptor.id
        home = descriptor.home
        name = descriptor.name
        directory = descriptor.directory
        kind = descriptor.kind
        parentId = descriptor.parentId
        refreshStatus()
    }

    public var descriptor: ProjectDescriptor {
        ProjectDescriptor(id: id, home: home, directory: directory, name: name, kind: kind, parentId: parentId)
    }

    /// The first character of a name, which stands for it on a project's tile.
    public static func initial(_ name: String) -> String {
        name.first.map(String.init) ?? "?"
    }

    /// Another computer's Home, which stands for its server.
    public var isRemoteHome: Bool { home && !serverId.isLocal }
    /// A coordinated project, whose folder the server manages; see `ProjectKind.coordinated`.
    public var isCoordinated: Bool { kind == .coordinated }

    /// Only this computer's folders can be checked here. Another computer's
    /// projects keep what their server last said.
    mutating func refreshStatus() {
        guard serverId.isLocal else { return }
        var isDirectory: ObjCBool = false
        let path = directory.rawValue
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        var gitIsFile = false
        if kind == .worktree {
            var gitDirectory: ObjCBool = false
            gitIsFile = FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &gitDirectory)
                && !gitDirectory.boolValue
        }
        status = exists && (kind != .worktree || gitIsFile) ? .available : .missing
    }

    func requireAvailable() throws {
        if status == .missing { throw AppError.invalidState("project folder is missing") }
    }

    /// The tabs a bulk close of `scope` around `anchor` closes; pinned tabs stay.
    public func closableTabs(around anchor: TabId, scope: TabCloseScope) -> [TabId] {
        guard let index = tabs.firstIndex(where: { $0.id == anchor }) else { return [] }
        return tabs.enumerated().filter { candidate, tab in
            guard !tab.pinned else { return false }
            switch scope {
            case .other: return candidate != index
            case .left: return candidate < index
            case .right: return candidate > index
            }
        }.map(\.element.id)
    }

    /// The tab shown once `tab` closes: its right neighbor, else its left.
    func tabAfterClose(_ tab: TabId) -> TabId? {
        guard let index = tabs.firstIndex(where: { $0.id == tab }) else { return nil }
        if index + 1 < tabs.count { return tabs[index + 1].id }
        return index > 0 ? tabs[index - 1].id : nil
    }
}

public enum TabCloseScope: Sendable {
    case other, left, right
}

extension ProjectDescriptor {
    /// `validate()` as an app-state error.
    func check() throws {
        do {
            try validate()
        } catch {
            throw AppError.invalidState("invalid project metadata")
        }
    }
}

extension ProjectMutation {
    /// `validate()` as an app-state error.
    func check() throws {
        do {
            try validate()
        } catch {
            throw AppError.invalidState("invalid project metadata")
        }
    }

    /// The project the edit is about.
    public var project: ProjectId {
        switch self {
        case .create(let descriptor): return descriptor.id
        case .rename(let id, _), .delete(let id), .pruneWorktree(let id): return id
        }
    }
}
