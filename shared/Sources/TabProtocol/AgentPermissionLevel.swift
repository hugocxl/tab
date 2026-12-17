import Foundation

/// What a conversation may do without asking, as the composer offers it: one list for every
/// provider, each provider taking the levels it can honor.
///
/// A level is a proxy over the two settings the server keeps on a conversation: Tab's
/// `AgentAccessMode`, how Tab answers the approvals a provider asks for, and the provider's own
/// `AgentNativePermissionMode`, what the provider asks about at all. Each provider maps a level
/// onto them its own way (`settings(for:)`), so a client sends both and reads a level back with
/// `init(provider:access:native:)`.
///
/// | Level        | Claude Code                    | Codex                                      | Antigravity        | Others                |
/// | ------------ | ------------------------------ | ------------------------------------------ | ------------------ | --------------------- |
/// | Ask          | `default`; reads run           | read-only sandbox, `untrusted`             | asks for every call | reads and searches run |
/// | Accept edits | `acceptEdits`                  | workspace-write sandbox, `on-request`      | —                  | —                     |
/// | Auto         | `auto`, Claude's reviewer      | workspace-write, `auto_review` reviewer    | agy's `auto`       | —                     |
/// | Full access  | Tab approves every request     | no sandbox, no prompts                     | agy's full access  | Tab approves all      |
///
/// Ask is the default for every provider: a prompt injected into something the agent reads
/// can't then run commands nobody sees.
public enum AgentPermissionLevel: String, Codable, Hashable, Sendable, CaseIterable {
    case ask, acceptEdits, auto, fullAccess

    /// Where every new conversation and every change of provider starts.
    public static let `default` = AgentPermissionLevel.ask

    /// The levels `provider` honors, least access first.
    public static func levels(for provider: AgentChatProvider) -> [AgentPermissionLevel] {
        switch provider {
        case .claude, .codex: [.ask, .acceptEdits, .auto, .fullAccess]
        case .antigravity: [.ask, .auto, .fullAccess]
        default: [.ask, .fullAccess]
        }
    }

    /// The access mode and native mode `provider` gets for this level.
    public func settings(for provider: AgentChatProvider) -> (access: AgentAccessMode, native: AgentNativePermissionMode?) {
        switch (self, provider) {
        case (.fullAccess, _): (.fullAccess, nil)
        case (.ask, .codex), (.ask, .antigravity): (.ask, nil)
        case (.ask, _): (.standard, nil)
        case (.acceptEdits, .claude): (.standard, .acceptEdits)
        case (.acceptEdits, _): (.standard, nil)
        case (.auto, .claude), (.auto, .codex): (.standard, .auto)
        // Antigravity's Auto is its own mode, which Tab's standard access selects.
        case (.auto, _): (.standard, nil)
        }
    }

    /// The level a conversation's settings amount to for `provider`: the one that maps to
    /// exactly them, else the closest one with no more access.
    public init(provider: AgentChatProvider, access: AgentAccessMode?, native: AgentNativePermissionMode?) {
        let access = access ?? .standard
        let levels = Self.levels(for: provider)
        if let exact = levels.first(where: { $0.settings(for: provider) == (access, native) }) {
            self = exact
        } else if access == .fullAccess {
            self = .fullAccess
        } else if native == .auto, levels.contains(.auto) {
            self = .auto
        } else if native == .acceptEdits, levels.contains(.acceptEdits) {
            self = .acceptEdits
        } else {
            self = .ask
        }
    }

    /// What a menu calls it.
    public var title: String {
        switch self {
        case .ask: "Ask"
        case .acceptEdits: "Accept edits"
        case .auto: "Auto"
        case .fullAccess: "Full access"
        }
    }

    /// A short line under the title for `provider`.
    public func summary(for provider: AgentChatProvider) -> String {
        switch (self, provider) {
        case (.ask, .codex): "Read-only; asks before edits and commands"
        case (.ask, .antigravity): "Asks before every tool call"
        case (.ask, _): "Asks before edits and commands"
        case (.acceptEdits, .codex): "Edits the folder; asks to go beyond it"
        case (.acceptEdits, _): "Edits files without asking"
        case (.auto, .claude): "Claude's reviewer decides what to ask"
        case (.auto, .codex): "Codex's reviewer decides what to ask"
        case (.auto, _): "\(provider.name) decides what to ask"
        case (.fullAccess, _): "Runs everything without asking"
        }
    }

    /// The whole of what it lets `provider` do, for a tooltip.
    public func help(for provider: AgentChatProvider) -> String {
        switch (self, provider) {
        case (.ask, .claude):
            "Claude Code reads and searches without asking, and asks before it edits files, runs commands or fetches pages."
        case (.ask, .codex):
            "Codex runs in a read-only sandbox and asks before it edits files or runs commands it doesn't trust."
        case (.ask, .antigravity):
            "Every tool call Antigravity asks about waits for you."
        case (.ask, _):
            "Reading and searching run without asking; edits, commands and everything else ask."
        case (.acceptEdits, .claude):
            "Claude Code edits files in the working folder without asking. Commands and everything else still ask."
        case (.acceptEdits, _):
            "Codex edits files and runs commands inside the working folder's sandbox, and asks before it leaves the sandbox."
        case (.auto, .claude):
            "Claude's own reviewer approves routine tool calls and asks you about the rest."
        case (.auto, .codex):
            "Codex runs in the working folder's sandbox and its own reviewer answers what it would ask you."
        case (.auto, _):
            "\(provider.name)'s own Auto mode approves routine tool calls and asks you about the rest."
        case (.fullAccess, _):
            "Tab approves every permission request, including commands and file changes, and the provider's sandbox is off. "
                + "Questions, leaving plan mode, edits of agent, Git and shell settings, and commands that name them still ask. "
                + "Anything the agent reads can steer it, so use this only with content you trust."
        }
    }
}
