import Foundation
import TabProtocol

/// Messages a long conversation no longer holds, loaded from the server's archive
/// above the ones it does, as the Mac's earlier timeline keeps them.
///
/// Archive positions don't change until the conversation is reset, so a page merges
/// by item ID wherever the retained window has moved since. Items a newer snapshot
/// trims, which the reader already had, stay where they were. When more were trimmed
/// than the timeline saw, as after a reconnect, the loaded pages are dropped rather
/// than shown with a hole in them; reading earlier again starts from the newest.
public struct AgentEarlierTimeline: Sendable {
    /// The conversation reset the loaded items belong to.
    public private(set) var resetID: SessionId?
    /// Loaded and carried items, oldest first, none of them retained.
    public private(set) var items: [AgentChatItem] = []
    /// The archive position of the oldest loaded item; nil until a page loads.
    public private(set) var cursor: Int?
    private var ids: Set<String> = []
    private var retained: [AgentChatItem] = []
    private var retainedTurns: [AgentChatTurn] = []
    private var carriedTurns: [AgentChatTurn] = []
    private var omitted = 0

    public init() {}

    /// A page has loaded since the last reset.
    public var isLoaded: Bool { cursor != nil }

    /// How many older messages stay hidden: those before the oldest loaded one, or every
    /// one the server trimmed before any loaded.
    public var hidden: Int { cursor ?? omitted }

    /// Whether older items can be read.
    public var canLoadMore: Bool { hidden > 0 }

    /// Whether `id` is shown, loaded or retained.
    public func holds(_ id: String) -> Bool { ids.contains(id) || retained.contains { $0.id == id } }

    /// Takes a new snapshot and returns it with the loaded items above its own, and the
    /// turns of carried items before its turns.
    public mutating func observe(_ snapshot: AgentChatSnapshot) -> AgentChatSnapshot {
        if snapshot.resetID != resetID {
            self = AgentEarlierTimeline()
            resetID = snapshot.resetID
        }
        let window = snapshot.items
        let windowIDs = Set(window.map(\.id))
        let newOmitted = snapshot.omittedItems ?? 0
        if isLoaded {
            let trimmed = retained.filter { !windowIDs.contains($0.id) && !ids.contains($0.id) }
            if newOmitted - omitted > trimmed.count {
                // A hole between the loaded items and the window: start again.
                let reset = resetID
                self = AgentEarlierTimeline()
                resetID = reset
            } else if !trimmed.isEmpty {
                items.append(contentsOf: trimmed)
                for item in trimmed { ids.insert(item.id) }
                let trimmedIDs = Set(trimmed.map(\.id))
                carriedTurns.append(contentsOf: retainedTurns.filter { trimmedIDs.contains($0.userItemID) })
            }
        }
        retained = window
        retainedTurns = snapshot.turns ?? []
        omitted = newOmitted
        guard !items.isEmpty else { return snapshot }
        var merged = snapshot
        merged.items = items.filter { !windowIDs.contains($0.id) } + window
        let windowTurnIDs = Set(retainedTurns.map(\.userItemID))
        merged.turns = carriedTurns.filter { !windowTurnIDs.contains($0.userItemID) } + retainedTurns
        return merged
    }

    /// Merges a page read `before` an archive position (nil for the newest). Returns false
    /// when it belongs to another reset of the conversation, or doesn't continue what's loaded.
    @discardableResult
    public mutating func accept(_ page: AgentEarlierItems, before: Int?, resetID reset: SessionId?) -> Bool {
        guard reset == resetID, before == cursor else { return false }
        let fresh = page.items.filter { !holds($0.id) }
        items.insert(contentsOf: fresh, at: 0)
        for item in fresh { ids.insert(item.id) }
        cursor = min(cursor ?? page.start, page.start)
        return true
    }
}
