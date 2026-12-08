import Foundation

/// Where an Antigravity edit lands, for its live preview. `replace_file_content` and
/// `multi_replace_file_content` send bare old and new snippets; `StartLine` only starts the
/// range agy searches. Each chunk is placed at its one whole-line match in the file as it was
/// before the edit, read while the call is still pending, and diffed line by line within a
/// budget. A chunk that can't be placed shows as a snippet with its line unknown; a call that
/// mixes both, or is too large to diff cheaply, is omitted rather than shown at a made-up line.
/// From the provider source's AntigravityEditLocation.ts.
enum AntigravityEditLocation {
    /// The largest file read to place an edit.
    static let preEditFileLimit = 1024 * 1024
    /// One budget for every chunk of a call: changed lines, and the text diffed at all.
    static let editDiffBudget = 1_000
    static let editTextBudget = 256 * 1024
    /// What a hunk header of an unplaced chunk ends with.
    static let snippetLabel = " snippet, line unknown"
    /// Lines of context around each change.
    static let context = 3

    enum Preview: Equatable {
        /// Hunks at their lines in the file.
        case placed(String)
        /// Hunks of snippets whose line isn't known.
        case snippet(String)
        /// Too large or too uncertain to show; the turn's own diff still has it.
        case omitted
    }

    struct Chunk {
        var target: String
        var replacement: String
        var startLine: Int?
        var endLine: Int?
    }

    /// The chunks an edit's input carries, in either casing; nil when it isn't an edit.
    static func chunks(_ raw: [String: Any], announcedLine: Int? = nil) -> [Chunk]? {
        func value(_ object: [String: Any], _ pascal: String, _ snake: String) -> Any? {
            object[pascal].flatMap { $0 is NSNull ? nil : $0 } ?? object[snake]
        }
        func line(_ value: Any?) -> Int? { (value as? NSNumber).flatMap { $0.intValue > 0 ? $0.intValue : nil } }
        func chunk(_ object: [String: Any]) -> Chunk? {
            guard let target = value(object, "TargetContent", "target_content") as? String,
                  let replacement = value(object, "ReplacementContent", "replacement_content") as? String else { return nil }
            return Chunk(target: target, replacement: replacement,
                         startLine: line(value(object, "StartLine", "start_line")), endLine: line(value(object, "EndLine", "end_line")))
        }
        if let list = value(raw, "ReplacementChunks", "replacement_chunks") as? [[String: Any]], !list.isEmpty {
            let decoded = list.compactMap(chunk)
            return decoded.count == list.count ? decoded : nil
        }
        guard var single = chunk(raw) else { return nil }
        if single.startLine == nil { single.startLine = announcedLine }
        return [single]
    }

    /// A small file's text, for placing an edit; nil for one too large or unreadable.
    static func readPreEditFile(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Int(info.st_size) <= preEditFileLimit,
              let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The preview of an edit's chunks. `file` is the file before the edit, given only while
    /// the call is pending; without it every chunk is a snippet.
    static func preview(_ chunks: [Chunk], file: String?) -> Preview? {
        guard !chunks.isEmpty else { return nil }
        let size = chunks.reduce(0) { $0 + $1.target.utf8.count + $1.replacement.utf8.count }
        guard size <= editTextBudget else { return .omitted }
        let text = file?.replacingOccurrences(of: "\r\n", with: "\n")
        var budget = editDiffBudget
        var placed: [(start: Int, hunks: [Hunk])] = []
        var snippets: [Hunk] = []
        for chunk in chunks {
            // Whether a changed last line break splits, joins or removes lines depends on what
            // follows the match; only a whole-line delete is certain.
            let targetEndsLine = chunk.target.hasSuffix("\n")
            if chunk.replacement.isEmpty ? !targetEndsLine : targetEndsLine != chunk.replacement.hasSuffix("\n") { return .omitted }
            guard let hunks = snippetHunks(chunk.target, chunk.replacement, budget: budget) else { return .omitted }
            if hunks.isEmpty, chunk.target != chunk.replacement { return .omitted }
            budget -= hunks.reduce(0) { $0 + $1.changed }
            guard budget >= 0 else { return .omitted }
            if let start = uniqueStartLine(text, snippet: chunk.target.replacingOccurrences(of: "\r\n", with: "\n"),
                                           from: chunk.startLine ?? 1, to: chunk.endLine ?? .max) {
                placed.append((start, hunks))
            } else {
                snippets += hunks
            }
        }
        // A placed hunk beside an unplaced one would still number the unplaced one from line 1.
        if !placed.isEmpty, !snippets.isEmpty { return .omitted }
        if !placed.isEmpty {
            var shift = 0
            var shifted: [Hunk] = []
            for (start, hunks) in placed.sorted(by: { $0.start < $1.start }) {
                for var hunk in hunks {
                    hunk.oldStart += start - 1
                    hunk.newStart += start - 1 + shift
                    shifted.append(hunk)
                }
                for hunk in hunks { shift += hunk.newCount - hunk.oldCount }
            }
            return .placed(shifted.map { $0.text() }.joined(separator: "\n"))
        }
        guard !snippets.isEmpty else { return nil }
        return .snippet(snippets.map { $0.text(label: snippetLabel) }.joined(separator: "\n"))
    }

    /// The 1-based line where `snippet`'s only match within lines `from`...`to` starts, when it
    /// spans whole lines; nil for none, several, or a match inside a line.
    static func uniqueStartLine(_ text: String?, snippet: String, from: Int = 1, to: Int = .max) -> Int? {
        guard let text, !snippet.isEmpty else { return nil }
        let haystack = Array(text.utf8), needle = Array(snippet.utf8)
        guard needle.count <= haystack.count else { return nil }
        var found: (line: Int, whole: Bool)?
        var line = 1, lineStart = 0, scanned = 0
        var index = 0
        let first = needle[0]
        while index + needle.count <= haystack.count {
            guard haystack[index] == first, haystack[index..<(index + needle.count)].elementsEqual(needle) else {
                index += 1
                continue
            }
            while scanned < index {
                if haystack[scanned] == 10 { line += 1; lineStart = scanned + 1 }
                scanned += 1
            }
            if line > to { break }
            if line >= from {
                if found != nil { return nil }
                let end = index + needle.count
                let whole = index == lineStart && (end == haystack.count || needle.last == 10 || haystack[end] == 10)
                found = (line, whole)
            }
            index += 1
        }
        return found?.whole == true ? found?.line : nil
    }

    // MARK: Diffing

    struct Hunk: Equatable {
        var oldStart: Int
        var oldCount: Int
        var newStart: Int
        var newCount: Int
        var lines: [String]
        var changed: Int { lines.filter { $0.hasPrefix("+") || $0.hasPrefix("-") }.count }

        func text(label: String = "") -> String {
            let old = oldCount == 0 ? oldStart - 1 : oldStart
            let new = newCount == 0 ? newStart - 1 : newStart
            return (["@@ -\(old),\(oldCount) +\(new),\(newCount) @@" + label] + lines).joined(separator: "\n")
        }
    }

    /// The hunks turning `old` into `new`, each a whole line apart, or nil past `budget`
    /// changed lines. A snippet without its last line break keeps the line's own.
    static func snippetHunks(_ old: String, _ new: String, budget: Int) -> [Hunk]? {
        let before = old.replacingOccurrences(of: "\r\n", with: "\n")
        let after = new.replacingOccurrences(of: "\r\n", with: "\n")
        let eol = before.hasSuffix("\n") ? "" : "\n"
        return hunks(lines(before + eol), lines(after + eol), maxEdits: budget)
    }

    static func lines(_ text: String) -> [String] {
        var lines = text.components(separatedBy: "\n")
        if text.hasSuffix("\n") { lines.removeLast() }
        return lines
    }

    enum Edit: Equatable { case keep, delete, insert }

    /// The shortest edit script from `a` to `b` (Myers, 1986), or nil when it needs more than
    /// `maxEdits` insertions and deletions.
    static func editScript(_ a: [String], _ b: [String], maxEdits: Int) -> [Edit]? {
        let n = a.count, m = b.count
        let maxD = min(n + m, maxEdits)
        guard maxD >= 0 else { return nil }
        let offset = maxD + 1
        var v = [Int](repeating: 0, count: 2 * maxD + 3)
        var trace: [[Int]] = []
        var reached: Int?
        outer: for d in 0...maxD {
            trace.append(v)
            for k in stride(from: -d, through: d, by: 2) {
                var x = k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1]) ? v[offset + k + 1] : v[offset + k - 1] + 1
                var y = x - k
                while x < n, y < m, a[x] == b[y] { x += 1; y += 1 }
                v[offset + k] = x
                if x >= n, y >= m { reached = d; break outer }
            }
        }
        guard let reached else { return nil }
        trace.append(v)
        var edits: [Edit] = []
        var x = n, y = m
        for d in stride(from: reached, to: 0, by: -1) {
            let previous = trace[d]
            let k = x - y
            let down = k == -d || (k != d && previous[offset + k - 1] < previous[offset + k + 1])
            let previousK = down ? k + 1 : k - 1
            let previousX = previous[offset + previousK]
            let previousY = previousX - previousK
            while x > previousX, y > previousY { edits.append(.keep); x -= 1; y -= 1 }
            edits.append(down ? .insert : .delete)
            if down { y -= 1 } else { x -= 1 }
        }
        while x > 0, y > 0 { edits.append(.keep); x -= 1; y -= 1 }
        return edits.reversed()
    }

    /// Unified hunks from `a` to `b`, with `context` lines around each change.
    static func hunks(_ a: [String], _ b: [String], maxEdits: Int) -> [Hunk]? {
        guard let script = editScript(a, b, maxEdits: maxEdits) else { return nil }
        // Each script step with the 0-based old and new line it stands at.
        var steps: [(edit: Edit, old: Int, new: Int)] = []
        var i = 0, j = 0
        for edit in script {
            steps.append((edit, i, j))
            switch edit {
            case .keep: i += 1; j += 1
            case .delete: i += 1
            case .insert: j += 1
            }
        }
        let changes = steps.indices.filter { steps[$0].edit != .keep }
        guard !changes.isEmpty else { return [] }
        var groups: [ClosedRange<Int>] = []
        for index in changes {
            let low = max(0, index - context), high = min(steps.count - 1, index + context)
            if let last = groups.last, low <= last.upperBound + 1 {
                groups[groups.count - 1] = last.lowerBound...max(last.upperBound, high)
            } else {
                groups.append(low...high)
            }
        }
        return groups.map { range in
            var lines: [String] = []
            var oldCount = 0, newCount = 0
            for step in steps[range] {
                switch step.edit {
                case .keep: lines.append(" " + a[step.old]); oldCount += 1; newCount += 1
                case .delete: lines.append("-" + a[step.old]); oldCount += 1
                case .insert: lines.append("+" + b[step.new]); newCount += 1
                }
            }
            let first = steps[range.lowerBound]
            return Hunk(oldStart: first.old + 1, oldCount: oldCount, newStart: first.new + 1, newCount: newCount, lines: lines)
        }
    }
}
