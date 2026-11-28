import TabProtocol

/// The kinds of pane content, as `PaneContent` cases without their data.
public enum PaneKind: Hashable, Sendable, CaseIterable {
    case terminal, agent, editor, diff, browser, simulator

    public init(_ content: PaneContent) {
        switch content {
        case .terminal: self = .terminal
        case .agent: self = .agent
        case .editor: self = .editor
        case .diff: self = .diff
        case .browser: self = .browser
        case .simulator: self = .simulator
        }
    }

    /// The kinds people create from the New Tab and New Pane menus, in order.
    public static let created: [PaneKind] = [.terminal, .agent, .browser, .simulator]

    /// The mark sidebar rows and the palette show for a pane of this kind,
    /// before its agent, command or file gives it a more specific one.
    public var glyph: AppIcon {
        switch self {
        case .terminal: return .bash
        case .agent: return .codeBlock
        case .editor: return .file
        case .diff: return .gitBranch
        case .browser: return .browser
        case .simulator: return .simulator
        }
    }

    /// The stroke glyph the pane header and New Pane menus show.
    public var symbol: ChromeIcon {
        switch self {
        case .terminal: return .terminal
        case .agent: return .code
        case .editor: return .file
        case .diff: return .gitBranch
        case .browser: return .globe
        case .simulator: return .phone
        }
    }

    public var name: String {
        switch self {
        case .terminal: return "Terminal"
        case .agent: return "Agent"
        case .editor: return "Editor"
        case .diff: return "Diff"
        case .browser: return "Browser"
        case .simulator: return "Simulator"
        }
    }
}
