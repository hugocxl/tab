import AppKit
import Network

/// The icons browser panes show for their pages. An icon loads the way its
/// page did, through the remote tab's server or this Mac's proxy, but with
/// no cookies or cache of the profile, so the request tells the site no
/// more than the page already did. Icons are kept per profile and network,
/// so one profile's sites never show in another's, and only the most
/// recent `limit` stay.
@MainActor
final class BrowserFavicons {
    static let shared = BrowserFavicons()
    /// The largest icon read, in bytes.
    nonisolated static let maximumBytes = 256 * 1024
    nonisolated static let timeout: TimeInterval = 10

    let limit: Int
    private var images: [String: NSImage] = [:]
    private var recency: [String] = []

    init(limit: Int = 256) {
        self.limit = limit
    }

    nonisolated static func key(profile: String, server: String?, href: String) -> String {
        "\(profile)|\(server ?? "local")|\(href)"
    }

    func image(for key: String) -> NSImage? {
        guard let image = images[key] else { return nil }
        touch(key)
        return image
    }

    func store(_ image: NSImage, for key: String) {
        images[key] = image
        touch(key)
        while recency.count > limit {
            images[recency.removeFirst()] = nil
        }
    }

    var count: Int { images.count }

    private func touch(_ key: String) {
        if let index = recency.lastIndex(of: key) { recency.remove(at: index) }
        recency.append(key)
    }

    // MARK: Fetching

    /// Whether a favicon request may go to `url`, first or after a redirect:
    /// only http(s), and in a remote tab never to this Mac's loopback, which
    /// would bypass the server's proxy.
    nonisolated static func allows(_ url: URL, remote: Bool) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host, !host.isEmpty else { return false }
        if remote, RemoteLoopback.isLoopbackHost(host) { return false }
        return true
    }

    /// A session for one pane's icons: through `proxy` when the page loads
    /// through one, else as `base` (this Mac's proxy settings).
    nonisolated static func session(remote: Bool, proxy: ProxyConfiguration?,
                                    base: URLSessionConfiguration) -> URLSession {
        let configuration = GuardedFetch.privateConfiguration(base, timeout: timeout)
        if let proxy { configuration.proxyConfigurations = [proxy] }
        let delegate = GuardedFetch.RedirectGuard { target, _ in allows(target, remote: remote) }
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    /// The icon at `url`, or `nil` when it can't be loaded or isn't one.
    nonisolated static func fetch(_ url: URL, session: URLSession, remote: Bool) async -> Data? {
        guard allows(url, remote: remote) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        return try? await GuardedFetch.data(for: request, session: session, limit: maximumBytes).0
    }
}
