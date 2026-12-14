import Foundation
import TabConnection
import TabProtocol

/// A cell in a terminal's content: history rows fetched so far, then the
/// screen, counted from the oldest fetched row.
public struct TerminalPoint: Comparable, Hashable, Sendable {
    public var row: Int
    public var column: Int

    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }

    public static func < (left: TerminalPoint, right: TerminalPoint) -> Bool {
        (left.row, left.column) < (right.row, right.column)
    }
}

/// Selected text in a terminal, end inclusive. The anchor stays put while the
/// head follows a finger, so dragging either handle past the other just
/// swaps which end is which.
public struct TerminalSelection: Equatable, Sendable {
    public enum End: Sendable {
        case start
        case end
    }

    public var anchor: TerminalPoint
    public var head: TerminalPoint

    public init(anchor: TerminalPoint, head: TerminalPoint) {
        self.anchor = anchor
        self.head = head
    }

    public var start: TerminalPoint { min(anchor, head) }
    public var end: TerminalPoint { max(anchor, head) }

    /// The selection with `end` moved to `point`, keeping the other end where it is.
    public func moving(_ end: End, to point: TerminalPoint) -> TerminalSelection {
        TerminalSelection(anchor: end == .start ? self.end : start, head: point)
    }

    /// The columns selected on `row`; the upper bound is `Int.max` when the
    /// selection runs on to the next row.
    public func columns(row: Int) -> Range<Int>? {
        guard row >= start.row, row <= end.row else { return nil }
        let from = row == start.row ? start.column : 0
        let to = row == end.row ? end.column + 1 : Int.max
        return from..<to
    }

    /// Every row from `first` through `last`, whole.
    public static func rows(_ rows: ClosedRange<Int>, columns: Int) -> TerminalSelection {
        TerminalSelection(anchor: TerminalPoint(row: rows.lowerBound, column: 0),
                          head: TerminalPoint(row: rows.upperBound, column: max(0, columns - 1)))
    }

    /// The word under `point` in a row's characters, or just that cell on a space.
    public static func word(in characters: [Character], at point: TerminalPoint) -> TerminalSelection {
        guard point.column < characters.count, !characters[point.column].isWhitespace else {
            return TerminalSelection(anchor: point, head: point)
        }
        let isWord = { (character: Character) in !character.isWhitespace && !"()[]{}<>\"'`|".contains(character) }
        var start = point.column
        var end = point.column
        while start > 0, isWord(characters[start - 1]) { start -= 1 }
        while end + 1 < characters.count, isWord(characters[end + 1]) { end += 1 }
        return TerminalSelection(anchor: TerminalPoint(row: point.row, column: start),
                                 head: TerminalPoint(row: point.row, column: end))
    }

    /// The selected text, one line per row with trailing spaces trimmed.
    public func text(characters: (Int) -> [Character]) -> String {
        (start.row...end.row).map { row in
            let line = characters(row)
            let from = row == start.row ? start.column : 0
            let to = row == end.row ? min(end.column + 1, line.count) : line.count
            return TerminalText.trimmed(from < to ? String(line[from..<to]) : "")
        }.joined(separator: "\n")
    }
}

/// Terminal rows as plain text.
public enum TerminalText {
    /// A row's characters, one per column: a wide character fills its first
    /// column and spaces fill the rest.
    public static func characters(_ runs: [Run]) -> [Character] {
        var characters: [Character] = []
        for run in runs {
            if run.text.utf8.count == Int(run.width), run.text.utf8.allSatisfy({ $0 < 0x80 }) {
                characters.append(contentsOf: run.text)
            } else {
                characters.append(run.text.first ?? " ")
                for _ in 1..<max(1, Int(run.width)) { characters.append(" ") }
            }
        }
        return characters
    }

    /// A row's text without trailing spaces.
    public static func line(_ runs: [Run]) -> String {
        trimmed(String(characters(runs)))
    }

    static func trimmed(_ text: String) -> String {
        var text = text
        while text.last == " " { text.removeLast() }
        return text
    }

    /// The rows the last command printed, in content coordinates, from the
    /// prompt marks the shell sets: between the last two prompts when the
    /// shell waits at the newest one, else from the newest prompt to the
    /// cursor while a command still runs. Nil without prompt marks or output.
    public static func lastOutput(prompts: Set<Int>, cursorRow: Int) -> ClosedRange<Int>? {
        let sorted = prompts.filter { $0 <= cursorRow }.sorted()
        guard let newest = sorted.last else { return nil }
        if newest == cursorRow {
            guard sorted.count > 1 else { return nil }
            let previous = sorted[sorted.count - 2]
            // The prompt row holds the command itself; its output starts below.
            return previous + 1 <= newest - 1 ? (previous + 1)...(newest - 1) : nil
        }
        return newest + 1 <= cursorRow ? (newest + 1)...cursorRow : nil
    }
}

extension RunGrid {
    /// The content row the cursor is on.
    public var cursorContentRow: Int { history.count + Int(cursor.row) }

    /// The number of content rows: fetched history, then the screen.
    public var contentRowCount: Int { history.count + rows.count }

    /// Content rows as text, one line each, with trailing blank lines dropped.
    public func text(rows range: ClosedRange<Int>) -> String {
        var lines = range.compactMap { contentRow($0).map(TerminalText.line) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// What the last command printed, as text; nil without prompt marks.
    public var lastOutputText: String? {
        TerminalText.lastOutput(prompts: prompts, cursorRow: cursorContentRow).map { text(rows: $0) }
    }
}
