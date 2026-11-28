import TabProtocol

extension AgentProvider {
    /// The provider's logo, drawn with `.mark` artwork; a generic agent mark
    /// for Gemini and for providers this build doesn't know.
    public var mark: AppIcon {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .openCode: return .opencode
        case .cursor: return .cursor
        case .copilot: return .copilot
        case .droid: return .droid
        case .pi: return .pi
        case .grok: return .grok
        case .kiro: return .kiro
        case .xal: return .xal
        case .antigravity: return .antigravity
        case .gemini: return .brain
        case .ohMyPi: return .ohMyPi
        case .unknown: return .brain
        }
    }
}

extension AgentChatProvider {
    /// The logo of conversations of this kind, drawn with `.mark` artwork.
    public var mark: AppIcon { activityProvider.mark }
}

extension AgentProviderConfig {
    /// The logo of the provider's kind, drawn with `.mark` artwork. Apps draw
    /// `accentColor` as a dot in its corner when it has one.
    public var mark: AppIcon { kind.mark }
}
