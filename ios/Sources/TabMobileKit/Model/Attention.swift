import Foundation
import TabProtocol

/// What asks for the person's eye across the lists: how many tabs need
/// attention, for the tab bar's badges and the app icon's, and the one agent
/// that needs them most, for the bar's accessory.
extension TabCard {
    /// Something in the tab waits for you, finished unread, or failed, as the
    /// list's Needs Attention filter counts it.
    public var needsAttention: Bool { status == .attention || status == .error }
}

/// An agent pane that waits for you, and the tab it is in.
public struct UrgentAgent: Hashable, Sendable {
    public var card: TabCard
    public var pane: CardPane

    /// What the accessory says the agent is doing.
    public var summary: String {
        switch pane.status {
        case .blocked: "Needs your attention"
        case .error: "Stopped with an error"
        default: "Finished"
        }
    }
}

extension ServerModel {
    /// How many of `cards` need attention.
    public static func attentionCount(_ cards: [TabCard]) -> Int {
        cards.count { $0.needsAttention }
    }

    /// The agent that most needs you among `cards`: one waiting for you, then
    /// one that failed, then one that finished unread; among equals the one
    /// waiting longest, then the first listed. Nil when none does.
    public static func mostUrgent(_ cards: [TabCard]) -> UrgentAgent? {
        func rank(_ status: CardPane.Status) -> Int? {
            switch status {
            case .blocked: 0
            case .error: 1
            case .done: 2
            default: nil
            }
        }
        var best: (agent: UrgentAgent, rank: Int, since: Date)?
        for card in cards {
            for pane in card.rows {
                guard case .agent = pane.icon, let rank = rank(pane.status) else { continue }
                let since = pane.workingSince ?? .distantFuture
                if let current = best, (current.rank, current.since) <= (rank, since) { continue }
                best = (UrgentAgent(card: card, pane: pane), rank, since)
            }
        }
        return best?.agent
    }

    /// The tab and pane showing `session`, as a tapped notification names it.
    public func pane(showing session: SessionId) -> (card: TabCard, pane: PaneId)? {
        guard let card = card(showing: session),
              let pane = card.tab.panes.first(where: { $0.content.activitySession == session }) else { return nil }
        return (card, pane.id)
    }
}
