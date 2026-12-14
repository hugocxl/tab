import Foundation
import TabProtocol

/// A link to another agent conversation, as the Mac writes them: `tab-thread://<repository>/<session>`,
/// or `tab-thread://<session>` for one of the same repository. Replies show it as a chip
/// that opens the conversation; a mention in the composer sends `[@Title](tab-thread://…)`.
public struct AgentThreadLink: Equatable, Sendable {
    public static let scheme = "tab-thread"
    public var session: SessionId
    public var repository: RepositoryId?

    public init(session: SessionId, repository: RepositoryId? = nil) {
        self.session = session
        self.repository = repository
    }

    /// Reads a link, or nil when `destination` isn't a well-formed thread link.
    public init?(_ destination: String) {
        let raw = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.lowercased().hasPrefix(Self.scheme + "://"), raw.utf16.count <= 512,
              let parts = URLComponents(string: raw), parts.scheme?.lowercased() == Self.scheme,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil, parts.fragment == nil,
              let host = parts.host, !host.isEmpty else { return nil }
        let path = parts.path.split(separator: "/", omittingEmptySubsequences: true)
        switch path.count {
        case 0:
            guard let session = SessionId(string: host) else { return nil }
            self.init(session: session)
        case 1:
            guard let repository = RepositoryId(string: host), let session = SessionId(string: String(path[0])) else { return nil }
            self.init(session: session, repository: repository)
        default: return nil
        }
    }

    public init?(_ url: URL) { self.init(url.absoluteString) }

    public var href: String { Self.scheme + "://" + (repository.map { $0.description + "/" } ?? "") + session.description }

    /// The Markdown a mention titled `title` sends, as the Mac's composer does.
    public func markdown(title: String) -> String {
        "[" + Self.escapeLabel("@" + Self.normalizedTitle(title)) + "](" + href + ")"
    }

    /// A known conversation title, else the link's own label without its `@`, else a short session ID.
    public func chipTitle(label: String?, knownTitle: String? = nil) -> String {
        if let knownTitle = knownTitle.map(Self.normalizedTitle), !knownTitle.isEmpty { return knownTitle }
        var text = Self.normalizedTitle(label ?? "")
        if text.hasPrefix("@") { text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces) }
        if text.isEmpty || text.lowercased().hasPrefix(Self.scheme + "://") {
            return "Conversation " + session.description.prefix(8)
        }
        return text
    }

    /// One line, at most 80 characters.
    public static func normalizedTitle(_ title: String) -> String {
        let line = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > 80 ? String(line.prefix(79)) + "…" : line
    }

    /// Escapes emphasis and code markers; unbalanced brackets become parentheses.
    static func escapeLabel(_ label: String) -> String {
        var depth = 0, balanced = true
        for character in label {
            if character == "[" { depth += 1 } else if character == "]" { depth -= 1; if depth < 0 { balanced = false } }
        }
        if depth != 0 { balanced = false }
        var result = ""
        for character in label {
            if !balanced, character == "[" { result.append("("); continue }
            if !balanced, character == "]" { result.append(")"); continue }
            if "\\*_`<>".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }
}
