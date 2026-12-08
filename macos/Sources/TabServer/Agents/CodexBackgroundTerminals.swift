import Foundation

/// Commands Codex runs in background terminals, which outlive the turn that started them:
/// `turn/interrupt` leaves such a terminal running, so Stop and a rewind end each with
/// `thread/backgroundTerminals/terminate`, and a turn's end asks
/// `thread/backgroundTerminals/list` which of its still-running commands live on.
///
/// Behavioral reference: orchestration-v2/Adapters/CodexAdapterV2.ts
/// (`terminateBackgroundTerminal`, `settleExitedCommandItems`).
struct CodexBackgroundTerminals {
    struct Terminal: Hashable {
        var threadID: String
        var processID: String
    }

    /// Most terminals followed at once.
    static let maxTracked = 64
    /// Most pages of `thread/backgroundTerminals/list` read.
    static let maxPages = 16

    /// Terminals known to be running, with the command item each belongs to.
    private(set) var running: [Terminal: String] = [:]

    var isEmpty: Bool { running.isEmpty }

    /// Notes the terminal a running command item names.
    mutating func track(threadID: String, processID: String, itemID: String) {
        let terminal = Terminal(threadID: threadID, processID: processID)
        guard running[terminal] == nil else { return }
        guard running.count < Self.maxTracked else { return }
        running[terminal] = itemID
    }

    /// Forgets a terminal whose command ended.
    mutating func ended(itemID: String) {
        running = running.filter { $0.value != itemID }
    }

    /// Forgets every terminal of `threadID` but those in `live`.
    mutating func reconcile(threadID: String, live: Set<String>) {
        running = running.filter { $0.key.threadID != threadID || live.contains($0.key.processID) }
    }

    /// Takes every terminal, as Stop ends them all.
    mutating func takeAll() -> [Terminal] {
        let all = running.keys.sorted { ($0.threadID, $0.processID) < ($1.threadID, $1.processID) }
        running.removeAll()
        return all
    }

    /// The process IDs a `thread/backgroundTerminals/list` page names, and its next cursor.
    static func page(_ response: [String: Any]) -> (processIDs: [String], next: String?) {
        let ids = (response["data"] as? [[String: Any]] ?? []).compactMap { entry -> String? in
            if let id = entry["processId"] as? String { return id }
            return (entry["processId"] as? NSNumber)?.stringValue
        }
        let next = (response["nextCursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (ids, next)
    }

    /// The process ID a `commandExecution` item names, when it runs in a terminal of its own.
    static func processID(_ item: [String: Any]) -> String? {
        if let id = item["processId"] as? String, !id.isEmpty, id.utf8.count <= 256 { return id }
        return (item["processId"] as? NSNumber)?.stringValue
    }
}
