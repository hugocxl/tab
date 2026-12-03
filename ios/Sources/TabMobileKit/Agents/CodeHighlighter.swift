import Foundation

/// A light, language-aware tokenizer for code blocks: comments, strings,
/// numbers and keywords, plus added and removed lines in a diff. It colors
/// code for reading; it isn't a parser.
public enum CodeHighlighter {
    public enum Token: Hashable, Sendable {
        case comment, string, number, keyword, type, added, removed, hunk
    }

    public struct Span: Hashable, Sendable {
        /// UTF-16 offsets into the code, for `NSAttributedString`.
        public var location: Int
        public var length: Int
        public var token: Token
    }

    /// Longer blocks are left plain, so a pasted log never stalls a scroll.
    public static let limit = 40_000

    public static func spans(_ code: String, language: String?) -> [Span] {
        let source = code as NSString
        guard source.length <= limit else { return [] }
        let language = Language(language)
        if language == .diff { return diff(source) }
        if language == .plain { return [] }
        return tokens(source, language: language)
    }

    enum Language: Equatable {
        case cLike, hash, sql, markup, diff, json, plain

        init(_ name: String?) {
            switch name?.lowercased() ?? "" {
            case "diff", "patch": self = .diff
            case "json", "jsonc", "json5": self = .json
            case "py", "python", "sh", "bash", "zsh", "shell", "console", "ruby", "rb", "yaml", "yml", "toml",
                 "make", "makefile", "dockerfile", "r", "perl", "pl", "elixir", "ex", "exs", "nix", "fish",
                 "ini", "conf", "properties":
                self = .hash
            case "sql", "lua", "haskell", "hs": self = .sql
            case "html", "xml", "svg", "plist", "vue", "svelte": self = .markup
            case "", "text", "txt", "plain", "plaintext", "log", "output", "markdown", "md": self = .plain
            default: self = .cLike
            }
        }

        var lineComments: [String] {
            switch self {
            case .cLike: ["//"]
            case .hash: ["#"]
            case .sql: ["--"]
            case .json: ["//"]
            case .markup, .diff, .plain: []
            }
        }

        var blockComment: (open: String, close: String)? {
            switch self {
            case .cLike, .json: ("/*", "*/")
            case .markup: ("<!--", "-->")
            case .sql: ("/*", "*/")
            case .hash, .diff, .plain: nil
            }
        }
    }

    static let keywords: Set<String> = [
        // Swift, Kotlin, Rust, Go, C-family, Java, C#
        "func", "let", "var", "if", "else", "guard", "return", "for", "in", "while", "repeat", "switch", "case",
        "default", "break", "continue", "struct", "class", "enum", "protocol", "extension", "import", "init",
        "deinit", "self", "Self", "super", "static", "private", "fileprivate", "internal", "public", "open",
        "final", "override", "mutating", "throws", "throw", "try", "catch", "do", "async", "await", "actor",
        "some", "any", "where", "typealias", "associatedtype", "inout", "defer", "nil", "true", "false",
        "fn", "mut", "impl", "trait", "pub", "use", "mod", "crate", "match", "loop", "move", "ref", "type",
        "package", "interface", "go", "chan", "select", "range", "map", "const", "fallthrough", "goto",
        "void", "int", "char", "float", "double", "long", "short", "unsigned", "signed", "bool", "auto",
        "sizeof", "typedef", "union", "extern", "volatile", "register", "namespace", "template", "typename",
        "new", "delete", "this", "virtual", "abstract", "extends", "implements", "instanceof", "null",
        "synchronized", "transient", "native", "boolean", "byte", "val", "object", "when", "fun", "data",
        // JavaScript, TypeScript
        "function", "export", "from", "as", "of", "yield", "undefined", "typeof", "keyof", "readonly",
        "declare", "satisfies", "constructor", "get", "set",
        // Python, Ruby, shell, Lua, SQL
        "def", "elif", "pass", "lambda", "with", "not", "and", "or", "is", "None", "True", "False", "global",
        "nonlocal", "raise", "except", "finally", "del", "assert", "end", "then", "fi", "done", "esac",
        "elsif", "unless", "until", "begin", "rescue", "ensure", "module", "require", "local", "echo",
        "export", "source", "SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "DELETE",
        "CREATE", "TABLE", "JOIN", "LEFT", "RIGHT", "INNER", "ON", "AND", "OR", "NOT", "NULL", "ORDER", "BY",
        "GROUP", "LIMIT", "AS", "select", "where", "insert", "update", "create", "table", "join",
    ]

    private static func tokens(_ source: NSString, language: Language) -> [Span] {
        var spans: [Span] = []
        let length = source.length
        var index = 0
        let lineComments = language.lineComments
        let block = language.blockComment
        func has(_ text: String, at position: Int) -> Bool {
            let count = (text as NSString).length
            return position + count <= length && source.substring(with: NSRange(location: position, length: count)) == text
        }
        func lineEnd(from position: Int) -> Int {
            let range = source.range(of: "\n", range: NSRange(location: position, length: length - position))
            return range.location == NSNotFound ? length : range.location
        }
        while index < length {
            let unit = source.character(at: index)
            if let block, has(block.open, at: index) {
                let search = NSRange(location: index + (block.open as NSString).length,
                                     length: length - index - (block.open as NSString).length)
                let close = source.range(of: block.close, range: search)
                let end = close.location == NSNotFound ? length : close.location + close.length
                spans.append(Span(location: index, length: end - index, token: .comment))
                index = end
                continue
            }
            if lineComments.contains(where: { has($0, at: index) }),
               language != .hash || index == 0 || isSpace(source.character(at: index - 1)) {
                let end = lineEnd(from: index)
                spans.append(Span(location: index, length: end - index, token: .comment))
                index = end
                continue
            }
            if unit == 34 || unit == 39 || unit == 96 { // " ' `
                // A lone apostrophe in prose-like code isn't a string.
                if unit == 39, language == .cLike, index > 0, isWord(source.character(at: index - 1)) {
                    index += 1
                    continue
                }
                var end = index + 1
                while end < length {
                    let next = source.character(at: end)
                    if next == 92 { end += 2; continue } // backslash
                    if next == unit { end += 1; break }
                    if next == 10, unit != 96 { break }
                    end += 1
                }
                end = min(end, length)
                spans.append(Span(location: index, length: end - index, token: .string))
                index = end
                continue
            }
            if isDigit(unit), index == 0 || !isWord(source.character(at: index - 1)) {
                var end = index + 1
                while end < length, isWord(source.character(at: end)) || source.character(at: end) == 46 { end += 1 }
                spans.append(Span(location: index, length: end - index, token: .number))
                index = end
                continue
            }
            if isWordStart(unit) {
                var end = index + 1
                while end < length, isWord(source.character(at: end)) { end += 1 }
                let word = source.substring(with: NSRange(location: index, length: end - index))
                if language == .json {
                    if word == "true" || word == "false" || word == "null" {
                        spans.append(Span(location: index, length: end - index, token: .keyword))
                    }
                } else if keywords.contains(word) {
                    spans.append(Span(location: index, length: end - index, token: .keyword))
                } else if language == .cLike, let first = word.unicodeScalars.first,
                          CharacterSet.uppercaseLetters.contains(first), word.count > 1 {
                    spans.append(Span(location: index, length: end - index, token: .type))
                }
                index = end
                continue
            }
            index += 1
        }
        return spans
    }

    private static func diff(_ source: NSString) -> [Span] {
        var spans: [Span] = []
        source.enumerateSubstrings(in: NSRange(location: 0, length: source.length), options: [.byLines, .substringNotRequired]) {
            _, range, _, _ in
            guard range.length > 0 else { return }
            let line = source.substring(with: NSRange(location: range.location, length: min(3, range.length)))
            if line.hasPrefix("+++") || line.hasPrefix("---") { return }
            switch line.first {
            case "+": spans.append(Span(location: range.location, length: range.length, token: .added))
            case "-": spans.append(Span(location: range.location, length: range.length, token: .removed))
            case "@": spans.append(Span(location: range.location, length: range.length, token: .hunk))
            default: break
            }
        }
        return spans
    }

    private static func isSpace(_ unit: unichar) -> Bool { unit == 32 || unit == 9 || unit == 10 }
    private static func isDigit(_ unit: unichar) -> Bool { unit >= 48 && unit <= 57 }
    private static func isWordStart(_ unit: unichar) -> Bool {
        (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95 || unit == 64
    }
    private static func isWord(_ unit: unichar) -> Bool { isWordStart(unit) || isDigit(unit) }
}
