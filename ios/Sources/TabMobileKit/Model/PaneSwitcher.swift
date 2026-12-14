import Foundation
import TabCommon
import TabProtocol

/// The order and words a phone's pane switcher shows a tab's panes with, so
/// its chips, its title menu and its swipes agree.
public enum PaneSwitcher {
    /// `rows` in reading order, with a project's coordinator first, so the
    /// conversation that runs the project is always one swipe from the start.
    public static func ordered(_ rows: [CardPane], in tab: Tab, coordinator: SessionId?) -> [CardPane] {
        guard let coordinator,
              let index = rows.firstIndex(where: { tab.pane($0.id)?.content.agentSession == coordinator }) else { return rows }
        var ordered = rows
        ordered.insert(ordered.remove(at: index), at: 0)
        return ordered
    }

    /// The pane `offset` places from `current` in `ids`. A swipe stops at
    /// either end; the keyboard's next and previous pane go round.
    public static func neighbor(of current: PaneId?, in ids: [PaneId], offset: Int, wraps: Bool) -> PaneId? {
        guard !ids.isEmpty else { return nil }
        let index = current.flatMap { ids.firstIndex(of: $0) } ?? 0
        let next = index + offset
        if wraps { return ids[((next % ids.count) + ids.count) % ids.count] }
        return ids.indices.contains(next) && next != index ? ids[next] : nil
    }
}

extension ServerModel {
    /// `tab`'s panes as its switcher lists them: the card's rows, with the
    /// project's coordinator first in a project's tab.
    public func switcherPanes(in tab: Tab, repository: RepositoryId) -> [CardPane] {
        PaneSwitcher.ordered(rows(of: tab), in: tab, coordinator: projects[repository]?.coordinatorSession)
    }
}

extension CardPane.Status {
    /// The status in words, for menus and VoiceOver; nil while idle.
    public var spokenName: String? {
        switch self {
        case .idle: nil
        case .working: "Working"
        case .progress(let percent): "Working, \(percent)%"
        case .blocked: "Waiting for you"
        case .done: "Done"
        case .error: "Error"
        case .paused: "Paused"
        case .background: "Background shells running"
        case .running: "Running"
        }
    }
}
