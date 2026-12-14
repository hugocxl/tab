import Foundation
import Observation
import TabConnection
import TabProtocol

/// Requests for the Files screens.
extension ServerModel {
    /// A files request in `repository`.
    public func files(_ repository: RepositoryId, _ action: FilesAction) async throws -> FilesReply {
        guard let client else { throw ConnectError.failed("Not connected to \(server.name).") }
        return try await client.files(FilesRequest(repository: repository, action: action))
    }

    /// The absolute path of `path` in `repository`, as the Mac spells it, for Copy Path.
    public func absolutePath(_ path: String, in repository: RepositoryId) -> String? {
        guard let root = self.repository(repository)?.directory.rawValue else { return nil }
        return FileBrowsing.join(root, path)
    }
}

/// Pure helpers for browsing and searching a repository's files.
public enum FileBrowsing {
    /// Folders first, then files, each in Finder's order.
    public static func sorted(_ entries: [FileEntry]) -> [FileEntry] {
        entries.sorted { left, right in
            if left.isDirectory != right.isDirectory { return left.isDirectory }
            return left.name.rawValue.localizedStandardCompare(right.name.rawValue) == .orderedAscending
        }
    }

    /// `child` inside `parent`, where the empty path is the repository's folder.
    public static func join(_ parent: String, _ child: String) -> String {
        if parent.isEmpty { return child }
        if child.isEmpty { return parent }
        return parent.hasSuffix("/") ? parent + child : parent + "/" + child
    }

    /// The language name `CodeHighlighter` colors a file as, from its name.
    public static func language(forPath path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        switch name.lowercased() {
        case "makefile", "gnumakefile": return "make"
        case "dockerfile", "containerfile": return "dockerfile"
        case "gemfile", "rakefile", "podfile", "fastfile": return "ruby"
        case ".gitignore", ".gitattributes", ".env", ".npmrc", ".editorconfig": return "ini"
        case ".zshrc", ".bashrc", ".profile", ".zprofile": return "sh"
        default: break
        }
        let ext = (name as NSString).pathExtension.lowercased()
        return ext.isEmpty ? nil : ext
    }

    /// Paths whose names match `query`, best first, at most `limit`. Names
    /// that start with the query beat names that contain it, which beat
    /// paths that contain it, which beat paths with its letters in order;
    /// shorter paths first within each.
    public static func rank(_ paths: [String], query: String, limit: Int) -> [String] {
        let query = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return [] }
        var scored: [(score: Int, path: String)] = []
        for path in paths {
            let lowered = path.lowercased()
            let name = (lowered as NSString).lastPathComponent
            let score: Int
            if name == query {
                score = 0
            } else if name.hasPrefix(query) {
                score = 1
            } else if name.contains(query) {
                score = 2
            } else if lowered.contains(query) {
                score = 3
            } else if isSubsequence(query, of: lowered) {
                score = 4
            } else {
                continue
            }
            scored.append((score, path))
        }
        scored.sort { left, right in
            if left.score != right.score { return left.score < right.score }
            if left.path.count != right.path.count { return left.path.count < right.path.count }
            return left.path < right.path
        }
        return scored.prefix(limit).map(\.path)
    }

    static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var remaining = needle[...]
        for character in haystack where character == remaining.first {
            remaining = remaining.dropFirst()
            if remaining.isEmpty { return true }
        }
        return remaining.isEmpty
    }

    /// A content match's line without its indentation, and its matches as
    /// UTF-16 ranges into that text, for an attributed string.
    public static func preview(_ match: ContentMatch) -> (text: String, ranges: [NSRange]) {
        let characters = Array(match.preview)
        let leading = characters.prefix { $0 == " " || $0 == "\t" }.count
        let text = String(characters.dropFirst(leading))
        let ranges = match.ranges.compactMap { range -> NSRange? in
            let start = Int(range.start) - leading
            let end = min(Int(range.end), characters.count) - leading
            guard start >= 0, start < end else { return nil }
            let location = (String(characters[leading ..< leading + start]) as NSString).length
            let size = (String(characters[leading + start ..< leading + end]) as NSString).length
            return NSRange(location: location, length: size)
        }
        return (text, ranges)
    }

    /// The UTF-16 range of one-based `line` in `text`, for scrolling to a search result.
    public static func range(ofLine line: Int, in text: String) -> NSRange? {
        guard line >= 1 else { return nil }
        let source = text as NSString
        var start = 0
        var current = 1
        while current < line {
            let next = source.range(of: "\n", options: [], range: NSRange(location: start, length: source.length - start))
            guard next.location != NSNotFound else { return nil }
            start = next.location + 1
            current += 1
        }
        let end = source.range(of: "\n", options: [], range: NSRange(location: start, length: source.length - start))
        let stop = end.location == NSNotFound ? source.length : end.location
        return NSRange(location: start, length: stop - start)
    }
}

/// One folder of a repository, listed for the file browser.
@MainActor
@Observable
public final class FolderController {
    public enum Phase: Equatable {
        case loading
        case loaded([FileEntry])
        case failed(String)
    }

    public let server: ServerModel
    public let repository: RepositoryId
    /// Relative to the repository's folder; empty for the folder itself.
    public let path: String
    public private(set) var phase: Phase = .loading

    public init(server: ServerModel, repository: RepositoryId, path: String) {
        self.server = server
        self.repository = repository
        self.path = path
    }

    public func load() async {
        do {
            guard case .entries(let entries) = try await server.files(repository, .list(ServerPath(path))) else {
                throw ConnectError.failed("The Mac gave an unexpected reply.")
            }
            phase = .loaded(FileBrowsing.sorted(entries))
        } catch {
            if case .loaded = phase { return }
            phase = .failed(error.localizedDescription)
        }
    }

    /// A text file's content.
    public func read(_ path: String) async throws -> FileContent {
        guard case .content(let content) = try await server.files(repository, .read(ServerPath(path))) else {
            throw ConnectError.failed("The Mac gave an unexpected reply.")
        }
        return content
    }
}

/// Go to File and Find in Files for one repository. The file list is read
/// once and filtered here as the query changes; content searches run on the
/// Mac, the latest one winning.
@MainActor
@Observable
public final class FileSearchController {
    public enum Mode: Int, CaseIterable, Sendable {
        case names, contents

        public var title: String { self == .names ? "Names" : "Contents" }
    }

    public enum Results: Equatable {
        case idle
        case searching
        case names([String])
        case contents(ContentSearchResult)
        case failed(String)
    }

    public let server: ServerModel
    public let repository: RepositoryId
    public private(set) var results: Results = .idle
    @ObservationIgnored private var paths: [String]?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    public static let nameLimit = 200

    public init(server: ServerModel, repository: RepositoryId) {
        self.server = server
        self.repository = repository
    }

    /// Searches for `query`; an empty query clears the results.
    public func search(_ query: String, mode: Mode) {
        searchTask?.cancel()
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            results = .idle
            return
        }
        if mode == .names, let paths {
            results = .names(FileBrowsing.rank(paths, query: query, limit: Self.nameLimit))
            return
        }
        if case .idle = results { results = .searching }
        searchTask = Task {
            // Typing quickly sends only the last query.
            if mode == .contents { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            do {
                switch mode {
                case .names:
                    guard case .fileList(let list) = try await server.files(repository, .searchFiles(limit: 50_000)) else {
                        throw ConnectError.failed("The Mac gave an unexpected reply.")
                    }
                    paths = list.paths
                    guard !Task.isCancelled else { return }
                    results = .names(FileBrowsing.rank(list.paths, query: query, limit: Self.nameLimit))
                case .contents:
                    let request = ContentSearchQuery(query: query)
                    guard case .searchResults(let found) = try await server.files(repository, .searchContent(request)) else {
                        throw ConnectError.failed("The Mac gave an unexpected reply.")
                    }
                    guard !Task.isCancelled else { return }
                    results = .contents(found)
                }
            } catch {
                guard !Task.isCancelled else { return }
                results = .failed(error.localizedDescription)
            }
        }
    }
}
