import Foundation

/// How long an agent may say nothing while a turn runs before Tab acts on it.
///
/// Some agents reason, compact or run tools of their own for a long time without reporting
/// anything, so silence alone doesn't mean the agent is stuck. After `noticeAfter` the
/// conversation says the agent hasn't responded for that long and that Stop ends the turn,
/// and keeps waiting. Only after `stopAfter`, when set, does Tab stop the agent itself
/// and fail the turn, which loses what it was doing. A question waiting on the user pauses
/// the count, and any word from the agent restarts it.
struct AgentStallLimits: Sendable, Equatable {
    /// Silence after which the conversation shows a notice; 10 minutes by default.
    var noticeAfter: TimeInterval = 10 * 60
    /// The same while a tool the agent reported runs; an hour by default.
    var noticeAfterWhileToolsRun: TimeInterval = 60 * 60
    /// Silence after which Tab stops the agent and fails the turn; an hour by default.
    /// Nil never stops it: the user decides with Stop.
    var stopAfter: TimeInterval? = 60 * 60
    /// The same while a tool runs; nil by default, as a build or test run may take hours.
    var stopAfterWhileToolsRun: TimeInterval?
}
