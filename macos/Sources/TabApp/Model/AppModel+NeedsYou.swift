import AppKit
import TabCore
import TabProtocol

/// A pane whose agent or program is waiting on you: blocked on a question,
/// stopped with an error, or finished with a turn you haven't seen.
struct NeedsYouEntry: Equatable {
    var pane: PaneId
    var server: ServerId
    var session: SessionId
    var status: ActivityCardData.PaneRow.Status
    var icon: ActivityCardData.PaneRow.Icon
    var title: String
    var repository: String
    /// When it started waiting, as far as Tab knows.
    var since: Date?

    /// Blocked first, then errors, then finished turns; the longest waiting first within each.
    static func ordered(_ entries: [NeedsYouEntry]) -> [NeedsYouEntry] {
        entries.sorted { left, right in
            if left.status.urgency != right.status.urgency { return left.status.urgency > right.status.urgency }
            switch (left.since, right.since) {
            case let (l?, r?) where l != r: return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            default: return left.title.localizedStandardCompare(right.title) == .orderedAscending
            }
        }
    }

    var statusLabel: String {
        switch status {
        case .blocked: return "Waiting for you"
        case .error: return "Stopped with an error"
        default: return "Finished"
        }
    }
}

extension AppModel {
    /// Every pane that waits on you, most pressing first, as the sidebar's
    /// status rules see them.
    var needsYou: [NeedsYouEntry] {
        var entries: [NeedsYouEntry] = []
        for repository in state.repositories {
            let server = repository.serverId
            guard let connection = connections[server] else { continue }
            for tab in repository.tabs {
                for pane in tab.panes {
                    guard let session = pane.content.activitySession else { continue }
                    let row = ActivityCardData.paneRow(pane, active: false, server: server, model: self)
                    guard [.blocked, .error, .done].contains(row.status) else { continue }
                    let event = connection.activity.events.first { !$0.read && $0.session == session }
                    let since = event.map { Date(timeIntervalSince1970: TimeInterval($0.timestamp) / 1000) }
                        ?? connection.agent(session)?.workingSince.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
                    entries.append(NeedsYouEntry(pane: pane.id, server: server, session: session, status: row.status,
                                                 icon: row.icon, title: row.title, repository: repository.name, since: since))
                }
            }
        }
        return NeedsYouEntry.ordered(entries)
    }

    /// Focuses the next pane that needs you after the focused one, wrapping
    /// around. Beeps when nothing does.
    func focusNextNeedsYou() {
        let entries = needsYou
        guard !entries.isEmpty else { NSSound.beep(); return }
        let next = entries.firstIndex { $0.pane == activePane }.map { entries[($0 + 1) % entries.count] } ?? entries[0]
        openNeedsYou(next)
    }

    func openNeedsYou(_ entry: NeedsYouEntry) {
        focusPane(entry.pane)
        presenter?.bringToFront()
    }
}
