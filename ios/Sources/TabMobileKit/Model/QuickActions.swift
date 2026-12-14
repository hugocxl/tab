import Foundation
import TabProtocol

/// The Home Screen quick actions: a terminal and the agent chosen last in
/// Home, and that agent in the repository a tab opened in last.
public enum QuickAction: Hashable, Sendable {
    case newTerminal
    /// An agent in Home, on the provider with `provider` as its id.
    case newAgent(provider: String?)
    /// An agent in `repository` on `server`'s Mac.
    case newAgentIn(server: ServerId, repository: RepositoryId, provider: String?)

    /// The shortcut item's type.
    public var type: String {
        switch self {
        case .newTerminal: "newTerminal"
        case .newAgent: "newAgent"
        case .newAgentIn: "newAgentIn"
        }
    }

    /// What the shortcut item carries, read back by `init(type:userInfo:)`.
    public var userInfo: [String: String] {
        var info: [String: String] = [:]
        switch self {
        case .newTerminal: break
        case .newAgent(let provider):
            info["provider"] = provider
        case .newAgentIn(let server, let repository, let provider):
            info["server"] = server.uuid.uuidString
            info["repository"] = repository.uuid.uuidString
            info["provider"] = provider
        }
        return info
    }

    /// Reads back a shortcut item; the bundle's own type prefix is ignored.
    public init?(type: String, userInfo: [String: Any]?) {
        let info = userInfo ?? [:]
        let provider = info["provider"] as? String
        switch type.split(separator: ".").last.map(String.init) ?? type {
        case "newTerminal": self = .newTerminal
        case "newAgent": self = .newAgent(provider: provider)
        case "newAgentIn":
            guard let server = (info["server"] as? String).flatMap(UUID.init(uuidString:)),
                  let repository = (info["repository"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
            self = .newAgentIn(server: ServerId(uuid: server), repository: RepositoryId(uuid: repository), provider: provider)
        default: return nil
        }
    }
}

/// One quick action as the Home Screen shows it.
public struct QuickActionItem: Hashable, Sendable {
    public var action: QuickAction
    public var title: String
    public var subtitle: String?
}

extension AppModel {
    /// The quick actions for the paired Macs: none until one lists its
    /// repositories, and the last repository only while it still exists.
    public func quickActions(recent: RecentRepositories = RecentRepositories(),
                             memory: AgentChoiceMemory = AgentChoiceMemory()) -> [QuickActionItem] {
        guard let server = servers.first(where: { $0.home != nil }) else { return [] }
        var items = [QuickActionItem(action: .newTerminal, title: "New Terminal", subtitle: nil)]
        let provider = memory.choice(from: server.agentChoices)
        items.append(QuickActionItem(action: .newAgent(provider: provider?.id), title: "New Agent", subtitle: provider?.title))
        if let last = recent.last, let lastServer = self.server(last.server),
           let repository = lastServer.repository(last.repository), !repository.home {
            let provider = memory.choice(from: lastServer.agentChoices)
            items.append(QuickActionItem(action: .newAgentIn(server: last.server, repository: last.repository, provider: provider?.id),
                                         title: "New Agent in \(repository.name)", subtitle: provider?.title))
        }
        return items
    }
}
