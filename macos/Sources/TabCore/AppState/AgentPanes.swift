import Foundation
import TabProtocol

extension AppState {
    /// Opens an agent pane beside the repository's panes, or as a new tab in Home.
    @discardableResult
    public mutating func openAgent(_ repository: RepositoryId, provider: AgentChatProvider = .claude) throws -> PaneId {
        try openAgent(repository, session: SessionId(), provider: provider)
    }

    /// Opens a persisted conversation from an in-message link without allocating a new session.
    @discardableResult
    public mutating func openAgent(_ repository: RepositoryId, session: SessionId, provider: AgentChatProvider) throws -> PaneId {
        if let existing = self.repository(repository)?.tabs.flatMap(\.panes).first(where: {
            if case .agent(let found, _) = $0.content { return found == session }; return false
        }) {
            try focusPane(existing.id)
            revealCurrentRepository()
            return existing.id
        }
        let pane = Pane(content: .agent(session: session, provider: provider))
        let tab: TabId
        if isSingleTab(repository) {
            tab = try openPaneInContainer(repository, pane: pane, focusLeaf: window.activePane).0
        } else {
            try repositories[repositoryIndex(repository)].requireAvailable()
            tab = try addTab(repository, Tab(pane: pane))
        }
        try selectTab(repository, tab)
        try focusPane(pane.id)
        revealCurrentRepository()
        return pane.id
    }
}

/// Last explicit composer choices; optional fields retain provider defaults.
public struct AgentComposerPreferences: Codable, Equatable, Sendable {
    public var provider: AgentChatProvider
    /// Which of the server's providers of `provider`'s kind; nil is its built-in one.
    public var providerID: String?
    public var model: String?
    public var effort: AgentReasoningEffort?
    /// What `provider`'s conversations may do without asking; a change of provider starts at
    /// `AgentPermissionLevel.default` instead.
    public var permission: AgentPermissionLevel?
    public init(provider: AgentChatProvider, providerID: String? = nil, model: String?, effort: AgentReasoningEffort?,
                permission: AgentPermissionLevel?) {
        self.provider = provider; self.providerID = providerID; self.model = model; self.effort = effort; self.permission = permission
    }
}

extension AppState {
    public mutating func setAgentComposerDraft(_ draft: AgentComposerPreferences?, for pane: PaneId) {
        agentComposerDrafts[pane] = draft
        if let draft { agentComposerDefaults = draft }
    }
}
