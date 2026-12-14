import Foundation
import TabConnection
import TabProtocol

/// Find in a terminal's whole history, which the Mac searches: the query,
/// the matches found so far (newest first, as the server sends them), which
/// one is shown, and the next page to ask for.
public struct TerminalSearch: Equatable, Sendable {
    /// One page of a search, told apart by its token so a late reply for an
    /// older query is dropped.
    public struct Request: Equatable, Sendable {
        public var token: UInt64
        public var query: String
        public var ignoreCase: Bool
        public var before: HistoryCursor?
    }

    /// Stops paging once this many matches are in; more say nothing new on a phone.
    public static let maxMatches = 2000
    public static let pageSize: UInt16 = 200

    public var query = ""
    public var ignoreCase = true
    public private(set) var matches: [SearchMatch] = []
    /// The history total the matches count rows against.
    public private(set) var totalRows: UInt64 = 0
    public private(set) var current: Int?
    public private(set) var error: String?
    public private(set) var pending: Request?
    private var nextToken: UInt64 = 1
    private var restarted = false

    public init() {}

    /// Starts over with the current query; returns the first page to fetch.
    public mutating func restart() -> Request? {
        clear()
        restarted = false
        guard !query.isEmpty else { return nil }
        guard query.utf8.count <= Limits.maxSearchQuery else {
            error = "Search is too long"
            return nil
        }
        return request(before: nil)
    }

    /// Takes a page; returns the next page to fetch, if any.
    public mutating func receive(_ request: Request, _ result: Result<SearchPage, Error>) -> Request? {
        guard pending == request else { return nil }
        pending = nil
        switch result {
        case .success(let page):
            // History scrolled on between pages: the rows counted no longer line up.
            if request.before != nil, page.totalRows != totalRows { return stale() }
            totalRows = page.totalRows
            matches += page.matches
            if current == nil, !matches.isEmpty { current = 0 }
            guard matches.count < Self.maxMatches else { return nil }
            return page.next.map { self.request(before: $0) }
        case .failure(let failure as ClientError) where failure.serverCode == .staleHistoryCursor:
            return stale()
        case .failure(let failure):
            clear()
            error = (failure as? LocalizedError)?.errorDescription ?? "Couldn't search"
            return nil
        }
    }

    /// Moves to the next older match, or the next newer one, wrapping around.
    public mutating func step(older: Bool) {
        let count = matches.count
        guard count > 0 else { return }
        guard let index = current else {
            current = 0
            return
        }
        current = older ? (index + 1) % count : (index + count - 1) % count
    }

    public var currentMatch: SearchMatch? {
        current.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
    }

    public var isSearching: Bool { pending != nil }

    /// `3 of 12`, with an ellipsis while more pages come, or why it failed.
    public var counter: String {
        if let error { return error }
        if query.isEmpty { return "" }
        if matches.isEmpty { return pending == nil ? "No matches" : "Searching…" }
        let position = current.map { $0 + 1 } ?? 0
        return "\(position) of \(matches.count)\(pending == nil ? "" : "…")"
    }

    /// The matches on a content row of `grid`, and whether each is the one
    /// shown. None while the grid's history total differs from the search's,
    /// as rows would be counted from a different place.
    public func marks(in grid: RunGrid, contentRow index: Int) -> [(columns: Range<Int>, current: Bool)] {
        guard !matches.isEmpty, index >= 0, grid.historyTotal == totalRows,
              totalRows >= UInt64(grid.history.count) else { return [] }
        let row = totalRows - UInt64(grid.history.count) + UInt64(index)
        return matches.indices.compactMap { position in
            let match = matches[position]
            guard match.row == row, match.end > match.start else { return nil }
            return (Int(match.start)..<Int(match.end), position == current)
        }
    }

    private mutating func clear() {
        matches = []
        current = nil
        pending = nil
        error = nil
    }

    private mutating func stale() -> Request? {
        clear()
        guard !restarted else {
            error = "Output changed. Search again."
            return nil
        }
        restarted = true
        return request(before: nil)
    }

    private mutating func request(before: HistoryCursor?) -> Request {
        let request = Request(token: nextToken, query: query, ignoreCase: ignoreCase, before: before)
        nextToken &+= 1
        pending = request
        return request
    }

    public static func == (lhs: TerminalSearch, rhs: TerminalSearch) -> Bool {
        lhs.query == rhs.query && lhs.ignoreCase == rhs.ignoreCase && lhs.matches == rhs.matches
            && lhs.totalRows == rhs.totalRows && lhs.current == rhs.current && lhs.pending == rhs.pending
            && lhs.error == rhs.error
    }
}
