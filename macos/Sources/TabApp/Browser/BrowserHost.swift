import AppKit
import TabCore
import TabProtocol

/// A browser pane as `tab browser list` reports it.
public struct BrowserTab: Equatable, Sendable {
    /// The pane's ID, which `tab browser` commands name it by.
    public var tabId: String
    /// What the pane saves: its address and profile.
    public var state: BrowserPane
    /// Whether it is the pane shown in its repository.
    public var active: Bool

    public init(tabId: String, state: BrowserPane, active: Bool) {
        self.tabId = tabId
        self.state = state
        self.active = active
    }
}

/// Whose network a browser pane loads pages from.
public enum BrowserNetwork: Equatable, Sendable {
    /// This Mac's.
    case local
    /// Another computer's server, through its tunnels.
    case remote(server: ServerId, name: String)

    var server: ServerId? {
        if case .remote(let server, _) = self { return server }
        return nil
    }
}

/// What browser panes and `BrowserAutomation` need from the app shell. The
/// shell owns panes, layouts and saving; the browser owns pages.
@MainActor
public protocol BrowserHost: AnyObject {
    var theme: AppTheme { get }
    /// The browser settings in effect.
    var browserSettings: BrowserSettings { get }
    var browserProfiles: BrowserProfiles { get }
    /// The network of the pane's tab: its server's.
    func browserNetwork(forTab tabId: String) -> BrowserNetwork
    /// Whether the server is connected now.
    func browserServerConnected(_ server: ServerId) -> Bool
    /// Returns a URL reachable from an external browser on this Mac for a
    /// loopback URL on `server` (starting a port forward if needed), or `nil`
    /// if forwarding failed.
    func externalLoopbackURL(for url: URL, on server: ServerId) -> URL?

    // MARK: From a pane

    /// A page opened a window: show `url` in a new browser pane next to
    /// `source`, with `profile` (a profile id). Returns the new pane's ID.
    @discardableResult
    func openBrowserPane(url: String, profile: String, from source: BrowserPaneController) -> String?
    /// The pane's address or profile changed; save `state` as its `BrowserPane`.
    func browserPane(_ pane: BrowserPaneController, didChange state: BrowserPane)
    /// The pane's title (the page title, else its host; `nil` for the start
    /// page) or icon changed.
    func browserPane(_ pane: BrowserPaneController, didChangeTitle title: String?, favicon: NSImage?)
    /// The favicon last shown for a page of `url`'s site, shown until the
    /// page's own arrives.
    func rememberedFavicon(for url: String) -> NSImage?
    /// A page at `url` showed `favicon`, for the next pages of its site.
    func browserPane(_ pane: BrowserPaneController, didLoadFavicon favicon: NSImage, for url: String)
    /// The page asked to close its window: close the pane if a page opened it.
    func browserPaneRequestsClose(_ pane: BrowserPaneController)
    /// Shows a short message, such as "Copied!" or a failed download.
    func showToast(_ message: String, isError: Bool)
    /// Opens Settings → Browser.
    func manageBrowserProfiles()
    /// Whether a closed browser pane can be opened again.
    var canReopenBrowserPane: Bool { get }
    /// Opens the browser pane closed last.
    func reopenBrowserPane()

    // MARK: Notes for agents

    /// The agents that can take notes from `pane`: those in its tab first.
    func annotationTargets(for pane: BrowserPaneController) -> [BrowserAnnotationTarget]
    /// Whether a new agent can open beside `pane` to take its notes.
    func canOpenAnnotationAgent(for pane: BrowserPaneController) -> Bool
    /// Adds `text` and `pictures` to an agent's draft and shows it: `target`,
    /// or a new agent beside `pane`. Returns once the draft holds them, and
    /// throws, adding nothing, when it can't take them.
    func deliverAnnotations(_ text: String, pictures: [BrowserAnnotationPicture], to target: BrowserAnnotationTarget?,
                            from pane: BrowserPaneController) async throws

    // MARK: For automation (`tab browser`)

    /// Opens a browser pane: as a new tab of Home with `newTab`; else on the
    /// `edge` (right when `nil`) of the pane `anchor` names, as `tab pane`
    /// names one, or of the pane showing the terminal or agent `beside`, else
    /// in the tab of `repository` (Home when `nil`), where Home gets a new tab.
    /// Throws a message for an unknown repository or pane.
    func openBrowserPane(url: String?, profile: String?, repository: String?, beside: SessionId?, newTab: Bool,
                         edge: Direction?, anchor: String?) throws -> BrowserPaneController
    func openBrowserPane(url: String?, profile: String?, repository: String?, beside: SessionId?, newTab: Bool,
                         edge: Direction?, anchor: String?, share: Int?, dock: Bool) throws -> BrowserPaneController
    /// The browser panes of the named repository, or of every repository when both
    /// are `nil`.
    func browserTabs(repository: String?, worktree: String?) throws -> [BrowserTab]
    /// The live pane for `tabId`, loading it hidden if it was never shown.
    func browserPane(tabId: String) -> BrowserPaneController?
    /// Closes the pane; `false` when there is no such browser pane.
    func closeBrowserPane(tabId: String) -> Bool
    /// The browser panes in the tab of the pane showing the terminal or
    /// agent `session`, the one it shows first.
    func browserTabs(near session: SessionId) -> [String]
}

extension BrowserHost {
    func openBrowserPane(url: String?, profile: String?, repository: String?, beside: SessionId?, newTab: Bool) throws
        -> BrowserPaneController {
        try openBrowserPane(url: url, profile: profile, repository: repository, beside: beside, newTab: newTab,
                            edge: nil, anchor: nil)
    }

    public func openBrowserPane(url: String?, profile: String?, repository: String?, beside: SessionId?, newTab: Bool,
                                edge: Direction?, anchor: String?, share: Int?, dock: Bool) throws -> BrowserPaneController {
        try openBrowserPane(url: url, profile: profile, repository: repository, beside: beside, newTab: newTab,
                            edge: edge, anchor: anchor)
    }

    public func annotationTargets(for pane: BrowserPaneController) -> [BrowserAnnotationTarget] { [] }
    public func canOpenAnnotationAgent(for pane: BrowserPaneController) -> Bool { false }
    public func deliverAnnotations(_ text: String, pictures: [BrowserAnnotationPicture], to target: BrowserAnnotationTarget?,
                            from pane: BrowserPaneController) async throws {
        throw BrowserScripts.Failure("No agent can take notes here.")
    }
    public var canReopenBrowserPane: Bool { false }
    public func reopenBrowserPane() {}
    public func browserNetwork(forTab tabId: String) -> BrowserNetwork { .local }
    public func rememberedFavicon(for url: String) -> NSImage? { nil }
    public func browserPane(_ pane: BrowserPaneController, didLoadFavicon favicon: NSImage, for url: String) {}
    public func browserServerConnected(_ server: ServerId) -> Bool { true }
    public func externalLoopbackURL(for url: URL, on server: ServerId) -> URL? { url }
    public func browserTabs(near session: SessionId) -> [String] { [] }
}
