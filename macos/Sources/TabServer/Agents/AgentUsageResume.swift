import Foundation
import TabProtocol

/// Carrying on a turn a usage limit stopped. tabd schedules this prompt for the limit's
/// reset as soon as the turn stops, so an agent left working picks up again by itself.
enum AgentUsageResume {
    /// Automatic resumes in a row without the agent replying or running a tool in between,
    /// after which a stopped turn waits for the user, so a limit that keeps refusing
    /// doesn't loop.
    static let maxAttempts = 3

    /// Automatic cross-provider failovers in a row without progress before falling back to wait-for-reset.
    static let maxFailovers = 2

    /// Resets further out than this, such as a monthly plan's, wait for the user.
    static let maxWait: TimeInterval = 8 * 24 * 60 * 60

    /// What the provider is told, and the queued message the pane shows until then.
    static let prompt = """
        Your usage limit has reset. Continue the task from where you left off before the limit stopped you. \
        Don't repeat work that already finished.
        """

    /// What a failover provider is told when taking over mid-task after another provider hit a usage limit.
    static let failoverPrompt = """
        The previous provider hit a usage limit. Continue the task from where it left off using the \
        conversation record above. Don't repeat work that already finished.
        """

    /// Resume prompts since the agent last replied, ran a tool, or the user last wrote.
    static func attemptsWithoutProgress(_ items: [AgentChatItem]) -> Int {
        var count = 0
        for item in items.reversed() {
            if item.kind == .assistant || item.kind == .tool { break }
            guard item.kind == .user else { continue }
            guard item.text == prompt else { break }
            count += 1
        }
        return count
    }
}
