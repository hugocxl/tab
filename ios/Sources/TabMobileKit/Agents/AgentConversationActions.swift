import Foundation
import TabProtocol

/// How much of the model's context the conversation's latest request used, as the Mac's
/// context indicator says it; no percentage when the provider gave no capacity.
public struct AgentContextMeter: Equatable, Sendable {
    public var usedTokens: Int
    public var contextWindow: Int?

    public init?(_ usage: AgentContextUsage?) {
        guard let usage, usage.usedTokens >= 0 else { return nil }
        usedTokens = usage.usedTokens
        contextWindow = usage.contextWindow.flatMap { $0 > 0 ? $0 : nil }
    }

    /// From 0, or nil without a capacity.
    public var fraction: Double? {
        contextWindow.map { min(1, Double(usedTokens) / Double($0)) }
    }

    /// Nearly full, when compacting helps most.
    public var isNearlyFull: Bool { (fraction ?? 0) > 0.9 }

    /// Such as "42% used · 84,000 / 200,000 tokens".
    public var summary: String {
        let count = usedTokens.formatted()
        guard let contextWindow, let fraction else { return "\(count) tokens used · capacity not reported" }
        let percent = (fraction * 100).formatted(.number.precision(.fractionLength(0...(fraction < 0.1 ? 1 : 0))))
        return "\(percent)% used · \(count) / \(contextWindow.formatted()) tokens"
    }

    /// Such as "42%", or "84k" without a capacity, for a compact control.
    public var shortLabel: String {
        if let fraction { return "\(Int((fraction * 100).rounded()))%" }
        return usedTokens >= 1000 ? "\(usedTokens / 1000)k" : "\(usedTokens)"
    }
}

/// Whether Edit from Here can go back to a sent message, as the Mac decides it.
public enum AgentRewindAvailability {
    /// Why `item` can't be edited from here in `snapshot`, or nil when it can.
    public static func reason(_ snapshot: AgentChatSnapshot?, item: AgentChatItem) -> String? {
        guard let snapshot else { return "The conversation isn't loaded yet." }
        guard item.kind == .user, !item.isAutomaticTurn, item.isComplete else { return "Only a message you sent can be edited from here." }
        guard let turn = snapshot.turns?.first(where: { $0.userItemID == item.id }) else {
            return "This message's turn is no longer kept, so the conversation can't go back to it."
        }
        guard turn.rewindable == true else { return "\(snapshot.provider.name) can't continue from before this message." }
        if snapshot.status == .working || snapshot.status == .waiting || snapshot.queuedPrompts?.isEmpty == false
            || snapshot.subagents?.contains(where: { $0.status == .running }) == true {
            return "Stop the agent and remove queued prompts first."
        }
        return nil
    }

    /// The turns from `item` on, which Edit from Here removes.
    public static func removedTurns(_ snapshot: AgentChatSnapshot, item: AgentChatItem) -> [AgentChatTurn] {
        let turns = snapshot.turns ?? []
        guard let index = turns.firstIndex(where: { $0.userItemID == item.id }) else { return [] }
        return Array(turns[index...])
    }

    /// Whether every removed turn recorded its changes, so the files can be put back.
    public static func canRestoreFiles(_ turns: [AgentChatTurn]) -> Bool {
        turns.allSatisfy { $0.checkpoint != nil } && turns.contains { ($0.checkpoint?.totalFiles ?? 0) > 0 }
    }

    /// Why this conversation's own work stops a revert now, or nil.
    public static func revertBlocked(_ snapshot: AgentChatSnapshot?) -> String? {
        guard let snapshot else { return nil }
        if snapshot.status == .working || snapshot.status == .waiting {
            return "Stop the agent first: it may be changing these files."
        }
        if snapshot.subagents?.contains(where: { $0.status == .running }) == true {
            return "This conversation's agents are still running and may change these files."
        }
        return nil
    }

    /// What a revert did, for a notice.
    public static func outcome(_ reply: AgentRevertReply) -> String {
        let unchanged = reply.unchanged?.count ?? 0
        if reply.reverted.isEmpty, unchanged > 0 { return "Already reverted: the files are as they were before this turn." }
        return reply.reverted.count == 1 ? "Reverted 1 file." : "Reverted \(reply.reverted.count) files."
    }
}

/// Always Allow on a pending approval, as the Mac offers it.
public enum AgentApprovalAlways {
    /// What Always Allow grants for `item`, such as “Always Allow commands starting with
    /// “npm test””, or nil where it isn't offered: only Claude takes it, for the grant the
    /// runtime proposed or, without one, a tool that is safe to grant whole.
    public static func title(_ item: AgentChatItem, provider: AgentChatProvider) -> String? {
        guard provider == .claude, item.kind == .approval, !item.isComplete else { return nil }
        if let grant = item.grant { return "Always Allow " + grant.summary }
        return AgentApprovalScope.keepsWholeToolGrant(item.text) ? "Always Allow Every \(item.text)" : nil
    }
}

/// A file changed since a turn stopped a revert or Edit from Here; nothing changed.
public struct AgentFileConflict: Error, Sendable {
    public var paths: [String]
}

/// What the server answered that the pane can act on.
public enum AgentConversationFailure: Error, LocalizedError, Sendable {
    case unexpectedReply

    public var errorDescription: String? { "The Mac answered in a way this app didn't expect." }
}
