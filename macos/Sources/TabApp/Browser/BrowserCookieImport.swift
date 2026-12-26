import AppKit
import TabCore
import WebKit

/// The sites a cookie import is limited to.
struct BrowserCookieScope: Equatable {
    let sites: [String]

    init(sites: [String]) { self.sites = sites }

    /// Sites as typed, apart by commas or spaces: host names or addresses.
    /// Throws for one that isn't a site, such as `com`, which would take in
    /// every site under it.
    init(typed text: String) throws {
        var sites: [String] = []
        for word in text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace }).map(String.init) {
            guard let site = Self.site(of: word) else { throw BrowserScripts.Failure("“\(word)” isn't a site, such as example.com") }
            if !sites.contains(site) { sites.append(site) }
        }
        guard !sites.isEmpty else { throw BrowserScripts.Failure("Enter at least one site") }
        self.sites = sites
    }

    /// The host an address or a typed host names, without `www.`.
    static func site(of text: String) -> String? {
        let address = text.contains("://") ? text : "https://" + text
        guard let parts = URLComponents(string: address), ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              var host = parts.host?.lowercased() else { return nil }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if host.hasPrefix("www."), host.dropFirst(4).contains(".") { host.removeFirst(4) }
        return host.contains(".") || host == "localhost" ? host : nil
    }

    /// Whether a site would get the cookie, or a site under it would: its
    /// own, its subdomains', and those a parent domain shares with it.
    func includes(_ cookie: ImportedCookie) -> Bool {
        let shared = cookie.domain.hasPrefix(".")
        let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !domain.isEmpty else { return false }
        return sites.contains { site in
            domain == site || domain.hasSuffix("." + site) || (shared && domain.contains(".") && site.hasSuffix("." + domain))
        }
    }
}

extension BrowserProfiles {
    /// Copies cookies from another browser into `store`: `scope`'s sites', or every site's.
    func importCookies(from source: ExternalBrowserProfile, scope: BrowserCookieScope?, into store: WKHTTPCookieStore) async throws -> Int {
        let read = try await Task.detached(priority: .userInitiated) { try BrowserImport.readCookies(source) }.value
        var written = 0
        for cookie in read where scope?.includes(cookie) ?? true {
            guard let cookie = cookie.httpCookie else { continue }
            await store.setCookie(cookie)
            written += 1
        }
        return written
    }
}

/// Import Cookies: which browser, and which sites, as a sheet.
@MainActor
final class BrowserCookieImportDialog: NSObject {
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 240), styleMask: [.titled], backing: .buffered, defer: true)
    private let source = PopUp(items: [], selected: "", label: "Browser")
    private let extent = PopUp(items: [], selected: "", label: "Sites to import")
    private let sites: InsetTextField
    private let error = makeLabel("", font: AppFont.footnote)
    private let spinner = NSProgressIndicator()
    private let cancel = PillButton("Cancel")
    private let start = PillButton("Import", style: .primary)
    private let sources: [ExternalBrowserProfile]
    private let site: String?
    private let run: (ExternalBrowserProfile, BrowserCookieScope?) async throws -> Void
    private static var open: BrowserCookieImportDialog?

    /// `site` is the page's, chosen to begin with; `run` imports.
    static func present(sources: [ExternalBrowserProfile], site: String?, profile: String, on window: NSWindow?,
                        run: @escaping (ExternalBrowserProfile, BrowserCookieScope?) async throws -> Void) {
        guard let window, open == nil else { return }
        let dialog = BrowserCookieImportDialog(sources: sources, site: site, profile: profile, run: run)
        open = dialog
        window.beginSheet(dialog.panel) { _ in open = nil }
    }

    private init(sources: [ExternalBrowserProfile], site: String?, profile: String,
                 run: @escaping (ExternalBrowserProfile, BrowserCookieScope?) async throws -> Void) {
        self.sources = sources
        self.site = site
        self.run = run
        sites = InsetTextField(value: site ?? "", placeholder: "example.com, example.org", label: "Sites", width: 280)
        super.init()
        let theme = AppTheme.shared
        panel.appearance = theme.nsAppearance
        source.setItems(sources.map { PopUp.Item(id: $0.displayName, title: $0.displayName) }, selected: sources.first?.displayName ?? "")
        var extents: [PopUp.Item] = []
        if let site { extents.append(PopUp.Item(id: "site", title: "This site (\(site))")) }
        extents += [PopUp.Item(id: "selected", title: "Selected sites"), PopUp.Item(id: "all", title: "All sites")]
        extent.setItems(extents, selected: extents[0].id)
        extent.onChange = { [weak self] _ in self?.extentChanged() }
        let note = makeLabel("Cookies bring your sign-ins into “\(profile)”, replacing the ones it has for those sites. macOS may ask to allow access to the browser's key.",
                             font: AppFont.footnote, color: theme.fgMuted)
        note.lineBreakMode = .byWordWrapping
        note.maximumNumberOfLines = 0
        note.preferredMaxLayoutWidth = 400
        error.textColor = theme.danger
        error.isHidden = true
        error.lineBreakMode = .byWordWrapping
        error.maximumNumberOfLines = 3
        error.preferredMaxLayoutWidth = 400
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        cancel.onPress = { [weak self] in self?.close() }
        cancel.keyEquivalent = "\u{1b}"
        start.onPress = { [weak self] in self?.submit() }
        start.keyEquivalent = "\r"
        let buttons = NSStackView(views: [spinner, NSView(), cancel, start])
        buttons.spacing = 8
        let stack = NSStackView(views: [makeLabel("Import Cookies", font: AppFont.title), row("From", source), row("Import", extent),
                                        row("Sites", sites), note, error, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 16, right: 20)
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        let background = ThemedBackground(color: { $0.bg })
        background.addSubview(stack)
        stack.pinEdges(to: background)
        panel.contentView = background
        extentChanged()
    }

    private func row(_ label: String, _ control: NSView) -> NSView {
        let text = makeLabel(label, font: AppFont.body, color: AppTheme.shared.fgMuted)
        text.alignment = .right
        text.widthAnchor.constraint(equalToConstant: 60).isActive = true
        let row = NSStackView(views: [text, control])
        row.spacing = 12
        return row
    }

    private func extentChanged() { sites.superview?.isHidden = extent.selectedId != "selected" }

    private func close() { panel.sheetParent?.endSheet(panel) }

    private func submit() {
        guard start.isEnabled, let from = sources.first(where: { $0.displayName == source.selectedId }) else { return }
        do {
            let scope: BrowserCookieScope?
            switch extent.selectedId {
            case "all": scope = nil
            case "site": scope = BrowserCookieScope(sites: [site].compactMap { $0 })
            default: scope = try BrowserCookieScope(typed: sites.stringValue)
            }
            error.isHidden = true
            start.isEnabled = false
            cancel.isEnabled = false
            spinner.startAnimation(nil)
            Task {
                do {
                    try await run(from, scope)
                    close()
                } catch { fail(error.localizedDescription) }
            }
        } catch { fail(error.localizedDescription) }
    }

    private func fail(_ message: String) {
        error.stringValue = message
        error.isHidden = false
        start.isEnabled = true
        cancel.isEnabled = true
        spinner.stopAnimation(nil)
    }
}
