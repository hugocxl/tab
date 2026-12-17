import Foundation

/// Which links the app opens from what a Mac, an agent or a terminal shows.
/// Anything else, such as `shortcuts://`, `tel:`, `file:`, `javascript:` or
/// `tab://pair`, could make the phone act on its own, so it is never opened.
public enum LinkPolicy {
    /// Web pages: the only links a terminal or a browser pane opens.
    public static let webSchemes: Set<String> = ["http", "https"]
    /// What an agent's reply may link to: web pages, mail, and its other conversations.
    public static let transcriptSchemes: Set<String> = webSchemes.union(["mailto", AgentThreadLink.scheme])

    /// Whether `url` is a web page with a host.
    public static func isWeb(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), webSchemes.contains(scheme) else { return false }
        return !(url.host() ?? "").isEmpty
    }

    /// A terminal's OSC 8 link target, when it is a web page.
    public static func terminalLink(_ uri: String) -> URL? {
        guard uri.utf16.count <= 4096, let url = URL(string: uri), isWeb(url) else { return nil }
        return url
    }

    /// Whether an agent's reply may open `url`.
    public static func isTranscriptLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), transcriptSchemes.contains(scheme) else { return false }
        return scheme == "mailto" || scheme == AgentThreadLink.scheme || isWeb(url)
    }
}
