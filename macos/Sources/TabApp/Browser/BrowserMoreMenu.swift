import AppKit
import TabCore

/// The toolbar's ⋯ menu.
extension BrowserPaneController {
    func moreMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, enabled: Bool = true, on: Bool = false, to menu: NSMenu, _ run: @escaping () -> Void) {
            let item = BrowserMenuItem(title, handler: run)
            item.isEnabled = enabled
            item.state = on ? .on : .off
            menu.addItem(item)
        }
        let shows = !isBlank && page.error == nil
        add("Find on Page…", enabled: shows, to: menu) { [weak self] in self?.showFind() }
        let zooms = NSMenu()
        zooms.autoenablesItems = false
        add("Zoom In", to: zooms) { [weak self] in self?.zoomIn() }
        add("Zoom Out", to: zooms) { [weak self] in self?.zoomOut() }
        add("Actual Size", to: zooms) { [weak self] in self?.resetZoom() }
        zooms.addItem(.separator())
        add("Fit to Width", enabled: shows && display.viewport == nil, on: display.fitWidth, to: zooms) { [weak self] in self?.toggleFitWidth() }
        let zoomItem = NSMenuItem(title: "Zoom (\(Int((zoom * 100).rounded()))%)", action: nil, keyEquivalent: "")
        zoomItem.submenu = zooms
        menu.addItem(zoomItem)
        let sizes = NSMenu()
        sizes.autoenablesItems = false
        add("Fill Pane", on: display.viewport == nil, to: sizes) { [weak self] in self?.endResponsiveMode() }
        sizes.addItem(.separator())
        for preset in BrowserViewportPreset.all {
            add("\(preset.title) (\(Int(preset.size.width)) × \(Int(preset.size.height)))", on: display.viewport != nil && display.device == preset.id,
                to: sizes) { [weak self] in self?.choose(preset) }
        }
        let sizeItem = NSMenuItem(title: "Responsive Mode", action: nil, keyEquivalent: "")
        sizeItem.submenu = sizes
        menu.addItem(sizeItem)
        menu.addItem(.separator())
        add("Hard Reload", enabled: !isBlank, to: menu) { [weak self] in self?.hardReload() }
        add("Copy Address", enabled: !isBlank, to: menu) { [weak self] in self?.copyAddress() }
        add("Open File…", enabled: network.server == nil, to: menu) { [weak self] in self?.chooseLocalFile() }
        menu.addItem(.separator())
        add("History…", to: menu) { [weak self] in self?.showHistory() }
        add("Reopen Closed Browser", enabled: host?.canReopenBrowserPane ?? false, to: menu) { [weak self] in self?.host?.reopenBrowserPane() }
        add("Import Cookies…", to: menu) { [weak self] in self?.showCookieImport() }
        menu.addItem(.separator())
        add("Web Inspector", enabled: webView != nil, to: menu) { [weak self] in self?.toggleWebInspector() }
        add("Browser Settings…", to: menu) { [weak self] in self?.host?.manageBrowserProfiles() }
        return menu
    }

    func showMoreMenu() {
        moreMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: toolbar.more.bounds.height + 4), in: toolbar.more)
    }

    /// Loads the page again without the cache.
    func hardReload() {
        guard page.error == nil else { return reload() }
        webView?.reloadFromOrigin()
    }

    func showHistory() {
        BrowserHistoryDialog.present(history: profiles.history(for: profile), profile: profile.name, on: view.window) { [weak self] url in
            self?.load(url)
            self?.focusPage()
        }
    }

    func showCookieImport() {
        let sources = BrowserImport.detect().filter(\.supportsCookies)
        guard !sources.isEmpty else {
            host?.showToast("No other browser's cookies can be read on this Mac", isError: true)
            return
        }
        let store = cookieStore, profiles = profiles
        BrowserCookieImportDialog.present(sources: sources, site: BrowserCookieScope.site(of: page.url), profile: profile.name,
                                          on: view.window) { [weak self] source, scope in
            let count = try await profiles.importCookies(from: source, scope: scope, into: store)
            guard count > 0 else { throw BrowserScripts.Failure("\(source.displayName) has no cookies for \(scope?.sites.joined(separator: ", ") ?? "any site")") }
            self?.host?.showToast("Imported \(count) \(count == 1 ? "cookie" : "cookies") from \(source.displayName)", isError: false)
            if self?.isBlank == false { self?.reload() }
        }
    }
}
