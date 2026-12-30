import Foundation
import TabProtocol

/// One row of an agent transcript as the phone shows it.
public enum TranscriptRow: Hashable, Sendable, Identifiable {
    case user(AgentChatItem)
    case assistant(AgentChatItem)
    case tool(AgentChatItem)
    case thinking(AgentChatItem)
    /// A notice from the agent or the server.
    case notice(AgentChatItem, isError: Bool)
    /// What a finished turn did on the way to its answer, folded under the prompt.
    case work(turn: String, duration: TimeInterval?, expanded: Bool)
    /// Tool calls and thoughts in a row, as one line that opens to show them.
    case steps(AgentStepGroup)
    /// The files a finished turn changed, which open its recorded diff.
    case changes(turn: String, checkpoint: AgentTurnCheckpoint)
    /// The agent is working on `turn`; its time leaves out waits for the user.
    case working(turn: AgentChatTurn?)
    /// A proposed plan, as Markdown with its status.
    case plan(AgentChatItem)
    /// The agent's task list; only a turn's latest one shows.
    case todo(AgentChatItem, AgentTodoList)
    /// A turn nobody typed, such as a report from an agent this conversation started.
    case automaticTurn(AgentChatItem, AgentAutomaticTurnNote)
    /// Older messages the conversation no longer holds, which load from the server's archive.
    case earlier(hidden: Int)
    /// A finished turn's last line: when it finished, and its answer to copy.
    case turnEnd(turn: String, completedAt: Date, reply: String)

    /// Which cell shows the row.
    public var kind: Int {
        switch self {
        case .user: 0
        case .assistant: 1
        case .tool: 2
        case .thinking: 3
        case .earlier: 4
        case .notice: 5
        case .work: 6
        case .working: 7
        case .changes: 8
        case .plan: 9
        case .todo: 10
        case .automaticTurn: 11
        case .turnEnd: 12
        case .steps: 13
        }
    }

    public var id: String {
        switch self {
        case .user(let item), .assistant(let item), .tool(let item), .thinking(let item),
             .plan(let item), .todo(let item, _), .automaticTurn(let item, _):
            item.id
        case .notice(let item, _): item.id
        case .work(let turn, _, _): "work-\(turn)"
        case .changes(let turn, _): "changes-\(turn)"
        case .turnEnd(let turn, _, _): "end-\(turn)"
        case .steps(let group): group.id
        case .working: "working"
        case .earlier: "earlier"
        }
    }
}

/// Consecutive tool calls and thoughts, summed up in one line.
public struct AgentStepGroup: Hashable, Sendable, Identifiable {
    /// Named after its first step, so it stays the same row as steps join it.
    public var id: String
    /// The steps' item ids, in order.
    public var steps: [String]
    /// "Edited 2 files, ran 3 commands", or while the agent works, its newest step.
    public var title: String
    /// The kind of step the title tells most about; nil for thoughts alone.
    public var category: AgentToolActivity.Category?
    /// Only thoughts, no tool calls.
    public var isThought: Bool
    /// How many calls failed.
    public var failures: Int
    public var expanded: Bool

    init(_ items: [AgentChatItem], live: Bool, expanded: Bool) {
        id = Self.id(first: items[0].id)
        steps = items.map(\.id)
        self.expanded = expanded
        let calls = items.filter { !AgentTranscript.isThought($0) }
        let actions = AgentWorkSummary.actions(calls.map { $0.tool ?? AgentToolActivity(name: $0.text) })
        isThought = calls.isEmpty
        failures = calls.count { $0.tool?.status == .failed }
        let running = items.last { $0.tool?.status == .running || !$0.isComplete }
        if live, !expanded, let newest = running ?? items.last {
            isThought = AgentTranscript.isThought(newest)
            category = newest.tool?.category
            title = isThought ? (newest.isComplete ? "Thought" : "Thinking") : ToolStep(newest).sentence
        } else if calls.count == 1 {
            category = calls[0].tool?.category
            title = ToolStep(calls[0]).sentence
        } else {
            category = actions.first?.category
            title = calls.isEmpty ? "Thought" : AgentWorkSummary.sentence(actions, naming: 2)
        }
    }

    static func id(first item: String) -> String { "steps-\(item)" }
}

public enum AgentTranscript {
    /// A prompt and what followed it, up to the next one.
    private struct Segment {
        var prompt: AgentChatItem?
        var items: [AgentChatItem] = []
        /// The turn it belongs to: its own, or the running one a message joined.
        var turn: AgentChatTurn?
        var opensTurn = false
    }

    /// The rows for `snapshot`, as a chat: each prompt and its answer, with the work in
    /// between folded once the turn has finished. While a turn runs, its messages show and
    /// its steps gather into one line per stretch. `expanded` holds the ids of the turns
    /// (their prompts') and step groups that are open. `earlierHidden` older messages, when
    /// any, are offered first.
    public static func rows(_ snapshot: AgentChatSnapshot?, expanded: Set<String>, earlierHidden: Int = 0) -> [TranscriptRow] {
        guard let snapshot else { return [] }
        var rows: [TranscriptRow] = earlierHidden > 0 ? [.earlier(hidden: earlierHidden)] : []
        // It stands still while the agent waits for an answer.
        let open = snapshot.turns?.last { $0.completedAt == nil }
        let working = snapshot.status == .working || snapshot.status == .waiting && open != nil
        let segments = segments(snapshot)
        var replies: [String] = []
        for (index, segment) in segments.enumerated() {
            if let prompt = segment.prompt {
                rows.append(AgentAutomaticTurnNote(prompt).map { .automaticTurn(prompt, $0) } ?? .user(prompt))
            }
            let isLast = index == segments.count - 1
            replies += append(segment, expanded: expanded, live: working && isLast, to: &rows)
            // A message that joined a turn leaves its end to what follows.
            guard isLast || segments[index + 1].opensTurn || segments[index + 1].turn == nil else { continue }
            appendEnd(segment.turn, replies: replies, to: &rows)
            replies = []
        }
        // Always last, below messages sent while the agent works.
        if working { rows.append(.working(turn: open)) }
        return rows
    }

    private static func segments(_ snapshot: AgentChatSnapshot) -> [Segment] {
        let turns = Dictionary((snapshot.turns ?? []).map { ($0.userItemID, $0) }, uniquingKeysWith: { _, last in last })
        let latestTodos = latestTodoLists(snapshot.items)
        var segments = [Segment()]
        for item in snapshot.items {
            if item.kind == .user {
                let own = turns[item.id]
                segments.append(Segment(prompt: item, turn: own ?? segments.last?.turn, opensTurn: own != nil))
                continue
            }
            // A turn rewrites its task list as it goes; earlier versions leave.
            if isTodoList(item), !latestTodos.contains(item.id) { continue }
            if row(for: item) != nil { segments[segments.count - 1].items.append(item) }
        }
        return segments
    }

    /// Adds what followed the prompt and returns the replies left in view.
    private static func append(_ segment: Segment, expanded: Set<String>, live: Bool, to rows: inout [TranscriptRow]) -> [String] {
        let folded = segment.turn?.completedAt == nil ? [] : foldedItems(segment.items)
        let turn = segment.prompt?.id ?? ""
        let isOpen = expanded.contains(turn)
        var replies: [String] = []
        var steps: [AgentChatItem] = []
        var showsFold = false

        func flushSteps(live: Bool = false) {
            guard let first = steps.first else { return }
            defer { steps = [] }
            // One step needs no line above it.
            if steps.count > 1 {
                let isOpen = expanded.contains(AgentStepGroup.id(first: first.id))
                rows.append(.steps(AgentStepGroup(steps, live: live, expanded: isOpen)))
                guard isOpen else { return }
            }
            rows += steps.compactMap(row)
        }

        for item in segment.items {
            if folded.contains(item.id) {
                if !showsFold {
                    showsFold = true
                    flushSteps()
                    let duration = segment.opensTurn ? segment.turn.flatMap { turn in turn.completedAt.map(turn.workingTime) } : nil
                    rows.append(.work(turn: turn, duration: duration, expanded: isOpen))
                }
                guard isOpen else { continue }
            } else if item.kind == .assistant {
                replies.append(item.text)
            }
            if isStep(item) {
                steps.append(item)
                continue
            }
            flushSteps()
            if let row = row(for: item) { rows.append(row) }
        }
        flushSteps(live: live)
        return replies
    }

    /// What a finished turn folds away: its steps, its task list, and what the agent said
    /// between steps. What it said after the last step is the answer, or failing that, the
    /// last thing it said. Errors, notices and plans stay.
    private static func foldedItems(_ items: [AgentChatItem]) -> Set<String> {
        let lastStep = items.lastIndex(where: isStep) ?? -1
        let lastReply = items.lastIndex { $0.kind == .assistant }
        return Set(items.enumerated().filter { index, item in
            isStep(item) || todoList(item) != nil
                || item.kind == .assistant && index < lastStep && index != lastReply
        }.map(\.element.id))
    }

    /// A finished turn ends with the files it changed, when it finished, and its answer to copy.
    private static func appendEnd(_ turn: AgentChatTurn?, replies: [String], to rows: inout [TranscriptRow]) {
        guard let turn, let completed = turn.completedAt else { return }
        if let checkpoint = turn.checkpoint, checkpoint.totalFiles > 0 {
            rows.append(.changes(turn: turn.userItemID, checkpoint: checkpoint))
        }
        guard !replies.isEmpty else { return }
        rows.append(.turnEnd(turn: turn.userItemID, completedAt: completed, reply: replies.joined(separator: "\n\n")))
    }

    /// The folds to open for `item` to show: its turn's, and its step group's.
    public static func folds(holding item: String, in snapshot: AgentChatSnapshot?) -> Set<String> {
        var folds: Set<String> = []
        if let turn = turn(holding: item, in: snapshot) { folds.insert(turn) }
        for case .steps(let group) in rows(snapshot, expanded: folds) where group.steps.contains(item) { folds.insert(group.id) }
        return folds
    }

    /// The prompt that started the turn holding `item`, when `item` is one of its steps.
    static func turn(holding item: String, in snapshot: AgentChatSnapshot?) -> String? {
        var turn: String?
        for candidate in snapshot?.items ?? [] {
            if candidate.kind == .user { turn = candidate.id }
            if candidate.id == item { return candidate.kind == .user ? nil : turn }
        }
        return nil
    }

    private static func row(for item: AgentChatItem) -> TranscriptRow? {
        switch item.kind {
        case .user: return AgentAutomaticTurnNote(item).map { .automaticTurn(item, $0) } ?? .user(item)
        case .assistant: return item.text.isEmpty ? nil : .assistant(item)
        // Answered approvals, automatic ones included, leave the transcript, as on the desktop.
        // A pending one is answered in its panel above the composer, a question in its form.
        case .approval: return nil
        case .notice: return .notice(item, isError: item.workContext?.itemType == "error")
        case .tool:
            if let list = todoList(item) { return .todo(item, list) }
            switch item.workContext?.itemType {
            case "reasoning": return .thinking(item)
            case "error": return .notice(item, isError: true)
            case "compaction", "system_notice": return .notice(item, isError: false)
            case "proposed_plan": return .plan(item)
            default: return .tool(item)
            }
        }
    }

    /// A tool call or a thought, rather than a tool item that reads as a message.
    private static func isStep(_ item: AgentChatItem) -> Bool {
        guard item.kind == .tool, todoList(item) == nil else { return false }
        return !["error", "compaction", "system_notice", "proposed_plan"].contains(item.workContext?.itemType ?? "")
    }

    static func isThought(_ item: AgentChatItem) -> Bool { item.workContext?.itemType == "reasoning" }

    private static func isTodoList(_ item: AgentChatItem) -> Bool {
        item.kind == .tool && item.workContext?.itemType == "todo_list"
    }

    /// The item's task list, when it is one that reads.
    private static func todoList(_ item: AgentChatItem) -> AgentTodoList? {
        isTodoList(item) ? AgentTodoList(detail: item.detail) : nil
    }

    /// The last todo list of each turn.
    private static func latestTodoLists(_ items: [AgentChatItem]) -> Set<String> {
        var latest: Set<String> = []
        var current: String?
        for item in items {
            if item.kind == .user {
                if let current { latest.insert(current) }
                current = nil
            } else if isTodoList(item) {
                current = item.id
            }
        }
        if let current { latest.insert(current) }
        return latest
    }
}
