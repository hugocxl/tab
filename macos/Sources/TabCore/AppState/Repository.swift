import Foundation

public enum RepositoryStatus: Sendable {
    case available
    /// The folder is gone: the repository can only be removed.
    case missing
}

/// A repository as this app shows it: the server's description and tabs. Its
/// tabs are never saved with it: `state.json` keeps each server's tabs.
public struct Repository: Codable, Equatable, Sendable, Identifiable {
    public var id: RepositoryId
    public var home: Bool
    public var name: String
    public var createdAt: Date?
    public var serverId: ServerId
    public var directory: ServerPath
    public var kind: RepositoryKind?
    public var parentId: RepositoryId?
    /// See `RepositoryDescriptor.runsSettingsCommands`; the server's catalog is its only
    /// source, so it isn't saved with the app's state.
    public var runsSettingsCommands = false
    /// The tabs shown, from its server; read from `state.json` only after a backup is restored.
    public internal(set) var tabs: [Tab]
    /// Checked on disk for this computer's repositories; never saved.
    public internal(set) var status: RepositoryStatus = .available

    enum CodingKeys: String, CodingKey {
        case id, home, name, createdAt, serverId, directory, kind, parentId, tabs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(RepositoryId.self, forKey: .id)
        home = try container.value(.home, false)
        name = try container.decode(String.self, forKey: .name)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        serverId = try container.decode(ServerId.self, forKey: .serverId)
        directory = try container.decode(ServerPath.self, forKey: .directory)
        kind = try container.decodeIfPresent(RepositoryKind.self, forKey: .kind)
        parentId = try container.decodeIfPresent(RepositoryId.self, forKey: .parentId)
        tabs = try container.value(.tabs, [SavedTab]()).map(\.tab)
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

    /// `server`'s repository as `descriptor` describes it, with no tabs yet.
    init(server: ServerId, descriptor: RepositoryDescriptor) {
        id = descriptor.id
        home = descriptor.home
        name = descriptor.name
        createdAt = Date()
        serverId = server
        directory = descriptor.directory
        kind = descriptor.kind
        parentId = descriptor.parentId
        runsSettingsCommands = descriptor.runsSettingsCommands == true
        tabs = []
        refreshStatus()
    }

    mutating func apply(_ descriptor: RepositoryDescriptor) {
        id = descriptor.id
        home = descriptor.home
        name = descriptor.name
        directory = descriptor.directory
        kind = descriptor.kind
        parentId = descriptor.parentId
        runsSettingsCommands = descriptor.runsSettingsCommands == true
        refreshStatus()
    }

    public var descriptor: RepositoryDescriptor {
        RepositoryDescriptor(id: id, home: home, directory: directory, name: name, kind: kind, parentId: parentId)
    }

    /// The first character of a name, which stands for it on a repository's tile.
    public static func initial(_ name: String) -> String {
        name.first.map(String.init) ?? "?"
    }

    /// Another computer's Home, which stands for its server.
    public var isRemoteHome: Bool { home && !serverId.isLocal }
    /// A project, whose folder the server manages; see `RepositoryKind.project`.
    public var isProject: Bool { kind == .project }

    /// Only this computer's folders can be checked here. Another computer's
    /// repositories keep what their server last said.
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
        if status == .missing { throw AppError.invalidState("repository folder is missing") }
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

extension RepositoryDescriptor {
    /// `validate()` as an app-state error.
    func check() throws {
        do {
            try validate()
        } catch {
            throw AppError.invalidState("invalid repository metadata")
        }
    }
}

extension RepositoryMutation {
    /// `validate()` as an app-state error.
    func check() throws {
        do {
            try validate()
        } catch {
            throw AppError.invalidState("invalid repository metadata")
        }
    }

    /// The repository the edit is about.
    public var repository: RepositoryId {
        switch self {
        case .create(let descriptor): return descriptor.id
        case .rename(let id, _), .delete(let id), .pruneWorktree(let id), .setRunsSettingsCommands(let id, _): return id
        }
    }
}
