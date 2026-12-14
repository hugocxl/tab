import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// What a New Pane or New Tab menu offers: a terminal, the agent chosen last,
/// and each of the Mac's other agents, with their logos.
@MainActor
enum NewPaneMenu {
    /// The menu's items; `open` gets the kind chosen and, for an agent, its provider.
    static func elements(on server: ServerModel,
                         open: @escaping (MobilePaneKind, AgentProviderConfig?) -> Void) -> [UIMenuElement] {
        let memory = AgentChoiceMemory()
        let choices = server.agentChoices
        let pick = { (provider: AgentProviderConfig) in
            memory.remember(provider)
            open(.agent(provider.kind), provider)
        }
        var elements: [UIMenuElement] = [
            UIAction(title: PaneKind.terminal.name, image: PaneKind.terminal.symbol.systemImage) { _ in open(.terminal, nil) },
        ]
        guard let last = memory.choice(from: choices) else { return elements }
        elements.append(UIAction(title: PaneKind.agent.name, subtitle: last.title, image: logo(last)) { _ in pick(last) })
        if choices.count > 1 {
            elements.append(UIMenu(title: "Other Agents", image: PaneKind.agent.symbol.systemImage, children: choices.map { provider in
                UIAction(title: provider.title, image: logo(provider), state: provider.id == last.id ? .on : .off) { _ in
                    pick(provider)
                }
            }))
        }
        return elements
    }

    /// The provider's logo at a menu's icon size.
    static func logo(_ provider: AgentProviderConfig) -> UIImage? {
        AgentLogo.image(provider, side: UIFontMetrics(forTextStyle: .body).scaledValue(for: 20))
    }
}
