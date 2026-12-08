import Foundation

/// Work a Claude process keeps waiting on while its conversation looks idle: `Monitor` tool
/// calls watching a command, a `ScheduleWakeup` due later, and `/loop` crons. Retiring the
/// process would silently drop them, so an idle conversation keeps it while any is pending.
///
/// Behavioral reference: the provider source's scheduled-wakeup and monitor tracking in
/// ClaudeAdapterV2.ts (`CLAUDE_SCHEDULED_WAKEUP_EARLY_FIRE_MARGIN_MS`, `session_crons`).
struct ClaudeBackgroundHolds: Equatable {
    /// Claude jitters a one-shot wakeup early, never before the requested time, which is at
    /// most a minute before the minute-rounded `scheduledFor` it reports; the rest is slack.
    static let wakeupEarlyFire: TimeInterval = 120
    static let maxTracked = 256

    /// `Monitor` tool calls, whose `local_bash` tasks are monitors.
    private(set) var monitorTools: Set<String> = []
    /// Running monitor tasks, by task ID.
    private(set) var monitors: Set<String> = []
    private var wakeupTools: Set<String> = []
    /// When the pending `ScheduleWakeup` fires.
    private(set) var wakeupAt: Date?
    private var cronTools: [String: String] = [:]
    /// The session's crons, by ID.
    private(set) var crons: Set<String> = []

    var isEmpty: Bool { monitors.isEmpty && wakeupAt == nil && crons.isEmpty }

    /// Whether anything is pending at `now`. A wakeup long past due no longer holds.
    func holds(now: Date = Date()) -> Bool {
        !monitors.isEmpty || !crons.isEmpty || wakeupAt.map { now < $0.addingTimeInterval(Self.wakeupEarlyFire) } == true
    }

    mutating func toolUse(id: String, name: String, input: Any?) {
        guard id.utf8.count <= 1024 else { return }
        switch name {
        case "Monitor": if monitorTools.count < Self.maxTracked { monitorTools.insert(id) }
        case "ScheduleWakeup": if wakeupTools.count < Self.maxTracked { wakeupTools.insert(id) }
        case "CronCreate": if cronTools.count < Self.maxTracked { cronTools[id] = "" }
        case "CronDelete":
            if let cron = (input as? [String: Any])?["id"] as? String { crons.remove(cron) }
        default: break
        }
    }

    /// A task started; true when it is a monitor's command.
    @discardableResult
    mutating func taskStarted(taskID: String, toolUseID: String?) -> Bool {
        guard let toolUseID, monitorTools.contains(toolUseID), monitors.count < Self.maxTracked else { return false }
        monitors.insert(taskID)
        return true
    }

    mutating func taskEnded(_ taskID: String) { monitors.remove(taskID) }

    /// Claude's list of its running background tasks: a monitor no longer in it has ended.
    mutating func backgroundTasks(_ listed: Set<String>) { monitors.formIntersection(listed) }

    /// A tool's result. A wakeup's `scheduledFor` (milliseconds) replaces the pending one;
    /// `0`, as `stop: true` reports, or a failure clears it.
    mutating func toolResult(id: String, result: Any?, failed: Bool) {
        if wakeupTools.remove(id) != nil {
            let scheduled = ((result as? [String: Any])?["scheduledFor"] as? NSNumber)?.doubleValue
            if !failed, let scheduled, scheduled.isFinite, scheduled > 0 { wakeupAt = Date(timeIntervalSince1970: scheduled / 1000) }
            else { wakeupAt = nil }
        }
        if cronTools.removeValue(forKey: id) != nil, !failed {
            let object = result as? [String: Any]
            let cron = object?["id"] as? String ?? object?["cronId"] as? String ?? id
            if crons.count < Self.maxTracked { crons.insert(cron) }
        }
    }

    /// The `session_crons` a Stop hook or frame reports, replacing those known.
    mutating func sessionCrons(_ value: Any?) {
        guard let list = value as? [Any] else { return }
        crons = Set(list.prefix(Self.maxTracked).compactMap { entry in
            (entry as? [String: Any])?["id"] as? String ?? entry as? String
        })
    }

    /// A turn Claude began by itself: a due or nearly due wakeup is what started it.
    mutating func turnStarted(now: Date = Date()) {
        if let wakeupAt, now >= wakeupAt.addingTimeInterval(-Self.wakeupEarlyFire) { self.wakeupAt = nil }
    }

    /// The process ended, and everything it held with it.
    mutating func reset() { self = ClaudeBackgroundHolds() }
}
