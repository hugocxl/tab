import Foundation
import TabProtocol

/// The `@` or `/` token the caret is in, which the composer offers suggestions for, as
/// the Mac's composer finds it: the whitespace-delimited token before the caret, outside
/// code. A `/` command only opens the message.
public struct AgentComposerTrigger: Equatable, Sendable {
    public enum Kind: Sendable { case mention, command }
    public var kind: Kind
    /// What follows the `@` or `/`.
    public var query: String
    /// The whole token, in UTF-16 offsets, which a suggestion replaces.
    public var range: NSRange

    public init(kind: Kind, query: String, range: NSRange) {
        self.kind = kind
        self.query = query
        self.range = range
    }

    /// The trigger at the caret `selection`, or nil when there's none.
    public static func parse(text: String, selection: NSRange) -> AgentComposerTrigger? {
        let ns = text as NSString
        guard selection.location != NSNotFound, selection.length == 0, selection.location <= ns.length,
              let caret = Range(selection, in: text)?.lowerBound else { return nil }
        var start = caret
        while start > text.startIndex {
            let previous = text.index(before: start)
            if text[previous].isWhitespace { break }
            start = previous
        }
        guard start < caret, !insideCode(text[..<start]) else { return nil }
        let prefix = text[start..<caret]
        guard let marker = prefix.first, marker == "@" || marker == "/" else { return nil }
        let kind: Kind = marker == "@" ? .mention : .command
        if kind == .command, !text[..<start].allSatisfy(\.isWhitespace) { return nil }
        let query = String(prefix.dropFirst())
        guard !query.contains(where: { "@`<>\"'".contains($0) }), !query.contains("://"),
              kind != .command || query.allSatisfy({ $0.isLetter || $0.isNumber || "-_:.".contains($0) }) else { return nil }
        var end = caret
        while end < text.endIndex, !text[end].isWhitespace { end = text.index(after: end) }
        return AgentComposerTrigger(kind: kind, query: query, range: NSRange(start..<end, in: text))
    }

    /// Whether an inline code span or a fence is open at the end of `prefix`.
    private static func insideCode(_ prefix: Substring) -> Bool {
        var fenced = false
        var ticks = 0
        for line in prefix.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fenced.toggle()
                continue
            }
            guard !fenced else { continue }
            ticks += line.filter { $0 == "`" }.count
        }
        return fenced || ticks % 2 == 1
    }
}

/// One suggestion above the composer: a command or skill for `/`, a file or another
/// conversation for `@`.
public struct AgentComposerSuggestion: Equatable, Sendable, Identifiable {
    public enum Kind: Sendable { case command, skill, file, thread }
    public var id: String
    public var kind: Kind
    public var title: String
    public var detail: String
    /// The text that replaces the trigger's token, ending in a space.
    public var insertion: String

    public init(id: String, kind: Kind, title: String, detail: String, insertion: String) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.insertion = insertion
    }
}

/// Another conversation a mention can link to.
public struct AgentMentionThread: Equatable, Sendable {
    public var session: SessionId
    public var repository: RepositoryId
    public var title: String

    public init(session: SessionId, repository: RepositoryId, title: String) {
        self.session = session
        self.repository = repository
        self.title = title
    }
}

public enum AgentComposerSuggestions {
    /// The most suggestions shown at once.
    public static let limit = 30

    /// Commands, then skills, whose name starts with `query`, then those that contain it;
    /// commands a pane can't run are left out.
    public static func commands(_ query: String, descriptors: [AgentCommandDescriptor], names: [String],
                                skills: [AgentComposerSkill]) -> [AgentComposerSuggestion] {
        var seen: Set<String> = []
        var all: [AgentComposerSuggestion] = []
        for descriptor in descriptors where seen.insert(descriptor.name).inserted {
            guard !AgentSlashCommand.unavailable(descriptor.name) else { continue }
            let hint = descriptor.argumentHint.map { " " + $0 } ?? ""
            all.append(AgentComposerSuggestion(id: "/" + descriptor.name, kind: descriptor.isSkill == true ? .skill : .command,
                                               title: "/" + descriptor.name + hint, detail: descriptor.description,
                                               insertion: "/" + descriptor.name + " "))
        }
        for name in names where seen.insert(name).inserted && !AgentSlashCommand.unavailable(name) {
            all.append(AgentComposerSuggestion(id: "/" + name, kind: .command, title: "/" + name, detail: "",
                                               insertion: "/" + name + " "))
        }
        for skill in skills where seen.insert("skill:" + skill.name).inserted {
            all.append(AgentComposerSuggestion(id: "skill:" + skill.id, kind: .skill, title: "/skill:" + skill.name,
                                               detail: skill.description, insertion: "/skill:" + skill.name + " "))
        }
        return ranked(all, query: query) { $0.insertion.dropFirst().trimmingCharacters(in: .whitespaces) }
    }

    /// Files whose path matches `query`, names first, shallow paths first when there's no query.
    public static func files(_ query: String, paths: [String]) -> [AgentComposerSuggestion] {
        let matches: [String]
        if query.isEmpty {
            matches = paths.sorted { depth($0) != depth($1) ? depth($0) < depth($1) : $0.localizedStandardCompare($1) == .orderedAscending }
        } else {
            let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            let named = paths.filter { ($0 as NSString).lastPathComponent.range(of: query, options: options) != nil }
            let namedSet = Set(named)
            let inPath = paths.filter { !namedSet.contains($0) && $0.range(of: query, options: options) != nil }
            matches = named.sorted { $0.count < $1.count } + inPath.sorted { $0.count < $1.count }
        }
        return matches.prefix(limit).map { path in
            let name = (path as NSString).lastPathComponent
            let folder = (path as NSString).deletingLastPathComponent
            return AgentComposerSuggestion(id: "file:" + path, kind: .file, title: name, detail: folder,
                                           insertion: (path.contains(where: \.isWhitespace) ? "@\"\(path)\"" : "@" + path) + " ")
        }
    }

    /// Conversations whose title matches `query`, as Markdown links to them.
    public static func threads(_ query: String, threads: [AgentMentionThread]) -> [AgentComposerSuggestion] {
        let all = threads.map { thread in
            AgentComposerSuggestion(id: "thread:\(thread.session)", kind: .thread, title: thread.title, detail: "Conversation",
                                    insertion: AgentThreadLink(session: thread.session, repository: thread.repository)
                                        .markdown(title: thread.title) + " ")
        }
        return ranked(all, query: query) { $0.title }
    }

    private static func depth(_ path: String) -> Int { path.filter { $0 == "/" }.count }

    private static func ranked(_ all: [AgentComposerSuggestion], query: String,
                               key: (AgentComposerSuggestion) -> String) -> [AgentComposerSuggestion] {
        guard !query.isEmpty else { return Array(all.prefix(limit)) }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let prefixed = all.filter { key($0).range(of: query, options: options.union(.anchored)) != nil }
        let ids = Set(prefixed.map(\.id))
        let contained = all.filter { !ids.contains($0.id) && key($0).range(of: query, options: options) != nil }
        return Array((prefixed + contained).prefix(limit))
    }
}
