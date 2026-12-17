import Foundation

/// A table in a message: its header, each column's alignment and its rows.
public struct MarkdownTable: Hashable, Sendable {
    public enum Alignment: Hashable, Sendable { case leading, center, trailing }

    public var header: [String]
    public var alignments: [Alignment]
    public var rows: [[String]]
}

/// A message split into the blocks that need their own view: fenced code,
/// tables, quotes, rules and `<details>` folds. Everything else stays
/// Markdown text, drawn as attributed text.
public enum MarkdownBlock: Hashable, Sendable {
    case text(String)
    /// `closed` is false while the fence is still streaming in.
    case code(language: String?, code: String, closed: Bool)
    case table(MarkdownTable)
    /// The quote's own Markdown, without its `>` markers.
    case quote(String)
    case rule
    case details(summary: String, body: String, open: Bool)

    /// How deep quotes and folds nest as views of their own; deeper ones
    /// stay text, so a message can't nest views without end.
    public static let maxDepth = 4

    /// Splits `markdown` into blocks. Unclosed fences and folds run to the
    /// end, so a reply that is still streaming already looks right. At
    /// `depth`, the nesting of the quote or fold `markdown` is inside, from
    /// `maxDepth` on quotes and folds are left as text.
    public static func parse(_ markdown: String, depth: Int = 0) -> [MarkdownBlock] {
        var parser = Parser(lines: markdown.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init), nests: depth < maxDepth)
        return parser.run()
    }

    private struct Parser {
        let lines: [String]
        /// Whether quotes and folds become blocks of their own.
        let nests: Bool
        var index = 0
        var text: [String] = []
        var blocks: [MarkdownBlock] = []

        init(lines: [String], nests: Bool) {
            self.lines = lines
            self.nests = nests
        }

        mutating func run() -> [MarkdownBlock] {
            while index < lines.count {
                let line = lines[index]
                if let fence = Self.fence(line) {
                    flush()
                    code(fence)
                } else if Self.isRule(line), text.last.map({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? true
                            || !line.contains("-") {
                    // A dash line under a paragraph is a heading underline, not a rule.
                    flush()
                    blocks.append(.rule)
                    index += 1
                } else if let table = table() {
                    flush()
                    blocks.append(.table(table))
                } else if nests, Self.quoteBody(line) != nil {
                    flush()
                    quote()
                } else if nests, line.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("<details") {
                    flush()
                    details()
                } else {
                    text.append(line)
                    index += 1
                }
            }
            flush()
            return blocks
        }

        mutating func flush() {
            defer { text.removeAll() }
            let joined = text.joined(separator: "\n").trimmingCharacters(in: .newlines)
            guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            blocks.append(.text(joined))
        }

        // MARK: Code

        struct Fence { var marker: Character; var count: Int; var indent: Int; var language: String? }

        static func fence(_ line: String) -> Fence? {
            let indent = line.prefix { $0 == " " }.count
            let rest = line.dropFirst(indent)
            guard let marker = rest.first, marker == "`" || marker == "~" else { return nil }
            let count = rest.prefix { $0 == marker }.count
            guard count >= 3 else { return nil }
            let info = rest.dropFirst(count).trimmingCharacters(in: .whitespaces)
            // A backtick fence's info string can't hold a backtick.
            if marker == "`", info.contains("`") { return nil }
            let language = info.split(separator: " ").first.map { String($0).lowercased() }
            return Fence(marker: marker, count: count, indent: indent, language: language?.isEmpty == false ? language : nil)
        }

        mutating func code(_ fence: Fence) {
            index += 1
            var body: [String] = []
            var closed = false
            while index < lines.count {
                let line = lines[index]
                index += 1
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.count >= fence.count, trimmed.allSatisfy({ $0 == fence.marker }) {
                    closed = true
                    break
                }
                // Lines lose the fence's own indent, as in a list item.
                let indent = min(fence.indent, line.prefix { $0 == " " }.count)
                body.append(String(line.dropFirst(indent)))
            }
            blocks.append(.code(language: fence.language, code: body.joined(separator: "\n"), closed: closed))
        }

        // MARK: Rules

        static func isRule(_ line: String) -> Bool {
            let stripped = line.filter { $0 != " " && $0 != "\t" }
            guard stripped.count >= 3, let first = stripped.first, "-*_".contains(first) else { return false }
            return line.prefix { $0 == " " }.count <= 3 && stripped.allSatisfy { $0 == first }
        }

        // MARK: Tables

        mutating func table() -> MarkdownTable? {
            guard index + 1 < lines.count, lines[index].contains("|"),
                  let alignments = Self.alignments(lines[index + 1]) else { return nil }
            let header = Self.cells(lines[index])
            guard header.count == alignments.count else { return nil }
            index += 2
            var rows: [[String]] = []
            while index < lines.count {
                let line = lines[index]
                guard line.contains("|"), !line.trimmingCharacters(in: .whitespaces).isEmpty else { break }
                var cells = Self.cells(line)
                if cells.count < header.count { cells += Array(repeating: "", count: header.count - cells.count) }
                rows.append(Array(cells.prefix(header.count)))
                index += 1
            }
            return MarkdownTable(header: header, alignments: alignments, rows: rows)
        }

        /// The delimiter row's alignments, such as `| :-- | :-: | --: |`.
        static func alignments(_ line: String) -> [MarkdownTable.Alignment]? {
            guard line.contains("-") else { return nil }
            let cells = cells(line)
            var result: [MarkdownTable.Alignment] = []
            for cell in cells {
                let left = cell.hasPrefix(":"), right = cell.hasSuffix(":")
                let dashes = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
                guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
                result.append(left && right ? .center : right ? .trailing : .leading)
            }
            // One column needs its pipes, or any dash line would start a table.
            if result.count == 1, !line.trimmingCharacters(in: .whitespaces).hasPrefix("|") { return nil }
            return result.isEmpty ? nil : result
        }

        /// A row's cells: pipes outside inline code split them, `\|` stays a pipe.
        static func cells(_ line: String) -> [String] {
            var row = line.trimmingCharacters(in: .whitespaces)
            if row.hasPrefix("|") { row.removeFirst() }
            if row.hasSuffix("|"), !row.hasSuffix("\\|") { row.removeLast() }
            var cells: [String] = []
            var current = ""
            var inCode = false
            var escaped = false
            for character in row {
                if escaped {
                    current.append(character == "|" ? "|" : "\\\(character)")
                    escaped = false
                    continue
                }
                switch character {
                case "\\": escaped = true
                case "`":
                    inCode.toggle()
                    current.append(character)
                case "|" where !inCode:
                    cells.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                default: current.append(character)
                }
            }
            if escaped { current.append("\\") }
            cells.append(current.trimmingCharacters(in: .whitespaces))
            return cells
        }

        // MARK: Quotes

        static func quoteBody(_ line: String) -> String? {
            let indent = line.prefix { $0 == " " }.count
            guard indent <= 3 else { return nil }
            let rest = line.dropFirst(indent)
            guard rest.first == ">" else { return nil }
            let body = rest.dropFirst()
            return String(body.first == " " ? body.dropFirst() : body)
        }

        mutating func quote() {
            var body: [String] = []
            while index < lines.count, let line = Self.quoteBody(lines[index]) {
                body.append(line)
                index += 1
            }
            blocks.append(.quote(body.joined(separator: "\n")))
        }

        // MARK: Details

        mutating func details() {
            let open = lines[index].lowercased().contains(" open")
            var depth = 0
            var collected: [String] = []
            while index < lines.count {
                let line = lines[index]
                index += 1
                let lower = line.lowercased()
                depth += lower.components(separatedBy: "<details").count - 1
                depth -= lower.components(separatedBy: "</details>").count - 1
                collected.append(line)
                if depth <= 0 { break }
            }
            var source = collected.joined(separator: "\n")
            source = source.replacingOccurrences(of: #"^\s*<details[^>]*>"#, with: "", options: [.regularExpression, .caseInsensitive])
            source = source.replacingOccurrences(of: #"</details>\s*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            var summary = "Details"
            if let range = source.range(of: #"<summary[^>]*>([\s\S]*?)</summary>"#, options: [.regularExpression, .caseInsensitive]) {
                let tag = String(source[range])
                summary = tag.replacingOccurrences(of: #"</?summary[^>]*>"#, with: "", options: [.regularExpression, .caseInsensitive])
                    .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                source.removeSubrange(range)
            }
            blocks.append(.details(summary: summary.isEmpty ? "Details" : summary,
                                   body: source.trimmingCharacters(in: .whitespacesAndNewlines), open: open))
        }
    }
}
