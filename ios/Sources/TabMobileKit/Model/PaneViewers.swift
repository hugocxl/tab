import Foundation
import TabProtocol

/// What the phone reads to show a Mac's editor and diff panes, read-only.
extension ServerModel {
    /// The text of the file at `path`, relative to `repository`.
    public func readText(_ path: String, in repository: RepositoryId) async throws -> FileContent {
        guard let client else { throw ConnectError.failed("Not connected to \(server.name).") }
        let reply = try await client.files(FilesRequest(repository: repository, action: .read(ServerPath(path))))
        guard case .content(let content) = reply else { throw ConnectError.failed("The Mac gave an unexpected reply.") }
        return content
    }

    /// The working tree's diff of `path`, or the index's when `staged`, as
    /// the Mac's diff pane reads it, with the usual context around changes.
    public func fileDiff(_ path: String, staged: Bool, in repository: RepositoryId) async throws -> GitDiff {
        let request = GitDiffRequest(path: ServerPath(path), staged: staged, lineLimit: PaneViewers.diffLineLimit)
        guard case .diff(let diff) = try await git(repository, .diff(request)) else {
            throw ConnectError.failed("The Mac gave an unexpected reply.")
        }
        return diff
    }
}

public enum PaneViewers {
    /// Rows a diff pane reads at most; a phone shows the rest on the Mac.
    public static let diffLineLimit: UInt32 = 20_000

    /// The language `CodeHighlighter` colors a file at `path` as: its
    /// extension, or its name for files such as a Makefile that have none.
    public static func language(forPath path: String) -> String? {
        let name = (path as NSString).lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty { return ext }
        switch name {
        case "makefile", "gnumakefile": return "makefile"
        case "dockerfile", "containerfile": return "dockerfile"
        case "gemfile", "rakefile", "podfile", "brewfile": return "ruby"
        default: return nil
        }
    }
}

/// A browser pane's address, and whether it is only on the Mac.
public struct BrowserAddress: Hashable, Sendable {
    public var url: URL

    /// An address as a browser pane keeps it; one typed without a scheme
    /// is a web page's. Only `http` and `https` pages are addresses, so a
    /// pane can't make the phone open another app's link.
    public init?(_ text: String?) {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let withScheme = text.contains("://") ? text : "http://" + text
        guard let url = URL(string: withScheme), LinkPolicy.isWeb(url) else { return nil }
        self.url = url
    }

    /// The Mac's own address, such as a dev server on `localhost`, which
    /// the phone reaches only through the Mac's name on the network.
    public var isOnMac: Bool {
        guard let host = url.host()?.lowercased() else { return false }
        return host == "localhost" || host.hasSuffix(".localhost") || host == "0.0.0.0" || host == "::1"
            || host == "[::1]" || host.hasPrefix("127.")
    }

    /// The port the page is served on.
    public var port: UInt16 {
        if let port = url.port, let value = UInt16(exactly: port) { return value }
        return url.scheme?.lowercased() == "https" ? 443 : 80
    }

    /// The address with the Mac's `host` in place of its own, for a Mac
    /// address the phone may reach over the network.
    public func onHost(_ host: String) -> URL? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.host = host
        return components?.url
    }

    /// The address without its scheme, as a browser's address bar shows it.
    public var display: String {
        let text = url.absoluteString
        guard let range = text.range(of: "://") else { return text }
        let rest = text[range.upperBound...]
        return rest.hasSuffix("/") && rest.filter({ $0 == "/" }).count == 1 ? String(rest.dropLast()) : String(rest)
    }
}
