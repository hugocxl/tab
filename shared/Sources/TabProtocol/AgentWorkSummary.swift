import Foundation

/// What a stretch of an agent's tool calls did, by kind, in a person's words:
/// "Edited 2 files, ran 3 commands and 4 more".
public enum AgentWorkSummary {
    /// What the calls did, by kind, most telling first: edits, then commands, agents, the
    /// web, reads and searches. Reads and edits count the files they touched, so three
    /// edits of one file read as one.
    public static func actions(_ tools: [AgentToolActivity]) -> [(category: AgentToolActivity.Category, count: Int)] {
        var counts: [AgentToolActivity.Category: Int] = [:]
        var files: [AgentToolActivity.Category: Set<String>] = [:]
        for tool in tools {
            let category = tool.category ?? .other
            counts[category, default: 0] += 1
            let paths = (tool.fileChanges?.map(\.path) ?? []) + (tool.filePaths ?? [])
                + (tool.fileChangeDetails.map { [$0.fileName] } ?? [])
            if category == .read || category == .edit, !paths.isEmpty { files[category, default: []].formUnion(paths) }
        }
        let order: [AgentToolActivity.Category] = [.edit, .command, .subagent, .web, .read, .search, .other]
        return order.compactMap { category in
            guard let count = counts[category] else { return nil }
            let touched = files[category]?.count ?? 0
            return (category, touched > 0 ? touched : count)
        }
    }

    /// One phrase per kind of action, as a person would say it: `ran 2 commands`, `read 3 files`.
    public static func phrase(_ category: AgentToolActivity.Category, _ count: Int) -> String {
        func plural(_ noun: String) -> String { count == 1 ? "1 \(noun)" : "\(count) \(noun)s" }
        switch category {
        case .command: return "ran " + plural("command")
        case .read: return "read " + plural("file")
        case .search: return "searched " + (count == 1 ? "once" : "\(count) times")
        case .edit: return "edited " + plural("file")
        case .web: return "browsed " + plural("page")
        case .subagent: return "ran " + plural("agent")
        case .other: return "used " + plural("tool")
        }
    }

    /// The first `named` kinds of action as a sentence, the rest counted together.
    public static func sentence(_ actions: [(category: AgentToolActivity.Category, count: Int)], naming named: Int) -> String {
        var parts = actions.prefix(named).map { phrase($0.category, $0.count) }
        let others = actions.dropFirst(named).reduce(0) { $0 + $1.count }
        if others > 0, let last = parts.popLast() { parts.append(last + " and \(others) more") }
        let words = parts.joined(separator: ", ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}
