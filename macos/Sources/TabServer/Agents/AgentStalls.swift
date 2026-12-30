import Foundation
import TabProtocol

/// Notices a project thread whose agent goes quiet in the middle of a turn. A coordinator ends its
/// turn and waits for reports, so a thread that hangs without failing would otherwise leave it, and
/// the user, waiting for good. Silence doesn't prove an agent is stuck, so nothing is stopped: the
/// thread shows since when it has said nothing, and its parent is told once and decides.
extension AgentSessions {
    struct QuietLimits: Sendable {
        /// Silence after which a thread counts as stalled.
        var plain: TimeInterval = 15 * 60
        /// The same while a tool or an agent of its own runs, such as a build or a test run.
        var whileToolsRun: TimeInterval = 30 * 60
    }

    /// Time that passes only while the computer is awake, so sleep doesn't count as silence.
    private static var uptime: TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    /// The agent said or did something: its silence, and any report of it still waiting, is over.
    /// Call on `queue`.
    func heard(_ entry: Entry) {
        entry.heardAt = Self.uptime
        if endSilence(entry) { touch(entry) }
    }

    /// Whether `entry` was silent until now. Call on `queue`.
    @discardableResult
    func endSilence(_ entry: Entry) -> Bool {
        guard entry.stalledSince != nil else { return false }
        entry.stalledSince = nil
        if entry.stallReported, let parent = entry.snapshot.parent.flatMap({ entries[$0] }) {
            try? mutateInbox(parent) { _ = $0.withdrawReport(on: entry.snapshot.session) }
        }
        entry.stallReported = false
        return true
    }

    /// Starts watching a thread that works; one check waits at a time, for when it would have been
    /// quiet long enough. Call on `queue` when `entry` changes.
    func watchForStall(_ entry: Entry) {
        guard entry.projectId != nil, !entry.stallWatched, entry.stalledSince == nil, entry.snapshot.status == .working else { return }
        // Its turn starts now.
        entry.heardAt = Self.uptime
        checkForStall(entry, in: quietLimits.plain)
    }

    private func checkForStall(_ entry: Entry, in delay: TimeInterval) {
        entry.stallWatched = true
        queue.asyncAfter(deadline: .now() + max(0.01, delay)) { [weak self, weak entry] in
            guard let self, let entry else { return }
            entry.stallWatched = false
            guard !stopping, !entry.resetting, entries[entry.snapshot.session] === entry,
                  entry.snapshot.status == .working else { return }
            let limit = isRunningTools(entry) ? quietLimits.whileToolsRun : quietLimits.plain
            // A turn that began without a word yet counts from its start, not from the turn before.
            let turn = entry.snapshot.turns?.last.map { Date().timeIntervalSince($0.startedAt) } ?? .infinity
            let quiet = min(Self.uptime - entry.heardAt, max(0, turn))
            guard quiet >= limit else { return checkForStall(entry, in: limit - quiet) }
            entry.stalledSince = Date(timeIntervalSinceNow: -quiet)
            reportStall(entry, quiet: quiet)
            touch(entry)
        }
    }

    private func isRunningTools(_ entry: Entry) -> Bool {
        entry.snapshot.items.reversed().prefix { $0.kind != .user }.contains { $0.kind == .tool && !$0.isComplete }
            || entry.snapshot.subagents?.contains { $0.status == .running } == true
    }

    /// Tells the parent that waits for this work. The work's own report is still owed.
    private func reportStall(_ entry: Entry, quiet: TimeInterval) {
        guard entry.owesReport, let parent = entry.snapshot.parent.flatMap({ entries[$0] }),
              parent.snapshot.status != .closed, !parent.resetting else { return }
        entry.stallReported = true
        let id = entry.snapshot.session.description
        let headline = "is still working but has said nothing for \(max(1, Int(quiet / 60))) minutes."
        let step = Server.latest(entry.snapshot).map { "\nLast seen: \($0)" } ?? ""
        deliverReport("""
        Thread "\(Server.thread(entry.snapshot).title)" (\(SessionName.of(entry.snapshot.session)), \(id)) \(headline)\(step)

        It may be stuck, or busy with something long. Look at it with `tab agent read \(id)`. If it is stuck, stop it with \
        `tab agent stop \(id)` and send it on with `tab thread send \(id) -- "…"`. If it only needs longer, end your turn: \
        Tab still sends you its report when it is done.
        """, on: entry.snapshot.session, headline: headline, to: parent)
    }
}
