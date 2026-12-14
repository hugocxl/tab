import Foundation
import TabProtocol

/// The agents a Mac can start, for New Pane menus and the New Tab sheet: the
/// providers turned on in its Settings › Agents, each account its own.
extension ServerModel {
    /// The Mac's enabled providers, custom ones and second accounts included;
    /// until it answers, the built-in kinds it starts with.
    public var agentChoices: [AgentProviderConfig] { Self.agentChoices(agentProviders) }

    static func agentChoices(_ state: AgentProvidersState?) -> [AgentProviderConfig] {
        guard let state else { return AgentChatProvider.builtIn.map(AgentProviderConfig.builtIn).filter(\.enabled) }
        return state.settings.providers.filter(\.enabled)
    }

    /// Opens `kind` for `provider` in `pane`: an agent pane starts its
    /// conversation on that provider instead of its kind's first one.
    func prepare(_ pane: Pane, for provider: AgentProviderConfig?) {
        guard let provider, !provider.isBuiltIn, let session = pane.content.agentSession else { return }
        openingProviders[session] = provider
    }
}

/// The agent provider chosen last, which quick "New Agent" actions start.
public struct AgentChoiceMemory {
    private let defaults: UserDefaults
    private static let key = "agent.lastProvider"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The remembered provider when `choices` still offer it, else one of
    /// its kind, else the first.
    public func choice(from choices: [AgentProviderConfig]) -> AgentProviderConfig? {
        guard let saved = defaults.dictionary(forKey: Self.key) as? [String: String] else { return choices.first }
        return choices.first { $0.id == saved["id"] } ?? choices.first { $0.kind.rawValue == saved["kind"] } ?? choices.first
    }

    /// The provider an agent of `kind` starts on: the remembered one when it
    /// is of that kind, else the kind's first; nil for a terminal or simulator.
    public func choice(from choices: [AgentProviderConfig], kind: MobilePaneKind) -> AgentProviderConfig? {
        guard case .agent(let agent) = kind else { return nil }
        if let remembered = choice(from: choices), remembered.kind == agent { return remembered }
        return choices.first { $0.kind == agent }
    }

    public func remember(_ provider: AgentProviderConfig) {
        defaults.set(["id": provider.id, "kind": provider.kind.rawValue], forKey: Self.key)
    }

    /// The kind chosen last, for the New Tab sheet before a Mac lists its providers.
    public var kind: AgentChatProvider? {
        (defaults.dictionary(forKey: Self.key)?["kind"] as? String).flatMap(AgentChatProvider.init(rawValue:))
    }
}
