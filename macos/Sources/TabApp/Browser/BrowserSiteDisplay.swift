import AppKit
import TabClient
import TabCore
import TabProtocol
import WebKit

/// How a profile shows one site: its zoom, and whether pages shrink to the pane's width.
struct BrowserSiteDisplay: Codable, Equatable {
    var zoom: Double?
    var fitWidth: Bool?

    var isDefault: Bool { zoom == nil && fitWidth == nil }
}

/// One profile's site zooms, in `site-display.json` in the profile's folder.
@MainActor
final class BrowserSiteDisplayStore {
    private let file: URL
    private var sites: [String: BrowserSiteDisplay]

    init(file: URL) {
        self.file = file
        sites = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: BrowserSiteDisplay].self, from: $0) } ?? [:]
    }

    /// What names a page's site: its host, with a port when the address has
    /// one, since each local port is another app. A server's sites are its
    /// own: its `localhost` isn't this Mac's. `nil` for pages without a host.
    nonisolated static func key(for url: String, server: ServerId?) -> String? {
        guard let parts = URLComponents(string: url), ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        let site = parts.port.map { "\(host):\($0)" } ?? host
        guard let server, !server.isLocal else { return site }
        return "\(server)|\(site)"
    }

    subscript(site: String) -> BrowserSiteDisplay {
        get { sites[site] ?? BrowserSiteDisplay() }
        set {
            guard self[site] != newValue else { return }
            sites[site] = newValue.isDefault ? nil : newValue
            save()
        }
    }

    func clear() {
        sites.removeAll()
        save()
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(sites) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

/// What a pane keeps about how its page shows, apart from the web view, so
/// a page made again shows the same way.
struct BrowserDisplayState {
    /// The site the page is on, whose zoom applies.
    var site: String?
    /// The zoom the user chose; the page's own is smaller while it is fitted.
    var siteZoom = 1.0
    var fitWidth = false
    /// The page's fixed size in CSS pixels, or `nil` when it fills the pane.
    var viewport: CGSize?
    /// Whether that size shrinks to be wholly visible.
    var fitsViewport = false
    /// The preset the size came from.
    var device: String?
    var userAgent: String?
    /// The color scheme an agent set.
    var appearance: NSAppearance?
    var fitGeneration = 0
    var resizeQueued = false
}

extension BrowserPaneController {
    nonisolated static let minimumFittedZoom = 0.25

    private var siteDisplays: BrowserSiteDisplayStore { profiles.siteDisplays(for: profile) }

    // MARK: Zoom

    /// The user's zoom: kept for the site, or in responsive mode only for
    /// the fixed size. Choosing one ends Fit to Width.
    func chooseZoom(_ value: Double) {
        let value = min(max(value, BrowserAddress.minimumZoom), BrowserAddress.maximumZoom)
        if display.viewport != nil {
            display.fitsViewport = false
            applyViewport(zoom: value)
            return
        }
        display.siteZoom = value
        display.fitWidth = false
        saveSiteDisplay()
        applyPageZoom(value)
    }

    /// Shrinks pages of this site until they fit the pane's width.
    func toggleFitWidth() {
        display.fitWidth.toggle()
        saveSiteDisplay()
        applyPageZoom(display.siteZoom)
        fitPageWidth()
    }

    private func saveSiteDisplay() {
        guard let site = display.site else { return }
        siteDisplays[site] = BrowserSiteDisplay(zoom: abs(display.siteZoom - 1) < 0.001 ? nil : display.siteZoom,
                                                fitWidth: display.fitWidth ? true : nil)
    }

    private func applyPageZoom(_ value: Double) {
        zoom = value
        webView?.pageZoom = value
        responsiveBar.update(display, zoom: zoom)
    }

    /// A page committed: another site brings its own zoom.
    func showSite(of url: String) {
        let site = BrowserSiteDisplayStore.key(for: url, server: network.server)
        guard site != display.site else { return }
        display.site = site
        let saved = site.map { siteDisplays[$0] } ?? BrowserSiteDisplay()
        display.siteZoom = min(max(saved.zoom ?? 1, BrowserAddress.minimumZoom), BrowserAddress.maximumZoom)
        display.fitWidth = saved.fitWidth ?? false
        if display.viewport == nil { applyPageZoom(display.siteZoom) }
    }

    /// Measures the page and zooms it out while it is wider than the pane.
    func fitPageWidth() {
        display.fitGeneration += 1
        guard display.fitWidth, display.viewport == nil, let webView else { return }
        let generation = display.fitGeneration
        applyPageZoom(display.siteZoom)
        Task { [weak self] in
            // Zooming out can change a page's layout, so measure again until it fits.
            for _ in 0 ..< 3 {
                let measured = try? await BrowserPage.run("""
                await new Promise(resolve => setTimeout(resolve, 60));
                const box = document.scrollingElement || document.documentElement;
                return box && box.scrollWidth > 0 ? box.clientWidth / box.scrollWidth : 1;
                """, in: webView, timeout: 5, world: .defaultClient)
                guard let self, self.webView === webView, self.display.fitGeneration == generation,
                      let ratio = measured?.number, ratio > 0, ratio < 0.99, self.zoom > Self.minimumFittedZoom else { return }
                self.applyPageZoom(max(self.zoom * ratio, Self.minimumFittedZoom))
            }
        }
    }

    // MARK: Fixed sizes

    /// Gives the page a fixed size in CSS pixels, or fills the pane again
    /// with `nil`. With `fits`, the page shrinks until all of it shows.
    func setViewport(_ size: CGSize?, fits: Bool = false, device: String? = nil) {
        guard ensureWebView() != nil else { return }
        display.viewport = size
        display.fitsViewport = fits && size != nil
        display.device = device
        applyViewport(zoom: display.siteZoom)
    }

    private func applyViewport(zoom chosen: Double) {
        // The bar takes its height from the page's space. That is worked out
        // here, since WebKit applies a second resize only after a round trip.
        var space = content.bounds.size
        if responsiveBar.isHidden { space.height -= Metrics.headerHeight }
        responsiveBar.isHidden = display.viewport == nil
        if let size = display.viewport {
            applyPageZoom(display.fitsViewport ? Self.fittingZoom(for: size, in: space) : chosen)
            viewport = CGSize(width: size.width * zoom, height: size.height * zoom)
        } else {
            viewport = nil
            applyPageZoom(display.siteZoom)
        }
        layOutWebView()
        fitPageWidth()
    }

    /// The largest zoom, at most 100%, that shows all of `size` in `space`.
    nonisolated static func fittingZoom(for size: CGSize, in space: CGSize) -> Double {
        guard space.width > 0, space.height > 0, size.width > 0, size.height > 0 else { return 1 }
        let zoom = min(max(min(space.width / size.width, space.height / size.height), minimumFittedZoom), 1)
        // A whole number of points, so the page is exactly as wide as asked.
        return (size.width * zoom).rounded(.down) / size.width
    }

    /// The pane changed size: fitted pages fit again, once it settles.
    func contentResized() {
        guard display.fitsViewport || display.fitWidth, !display.resizeQueued else { return }
        display.resizeQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.display.resizeQueued = false
                if self.display.fitsViewport { self.applyViewport(zoom: self.zoom) } else { self.fitPageWidth() }
            }
        }
    }

    /// Sizes the page as `name`, a preset, and sends its user agent;
    /// returns whether the page loads again for it.
    @discardableResult
    func emulate(device name: String, fits: Bool = false) throws -> Bool {
        guard let webView = ensureWebView() else { throw BrowserScripts.Failure("the built-in browser is disabled") }
        var userAgent: String?
        if name == "desktop" || name == "reset" {
            setViewport(nil)
        } else {
            guard let device = BrowserAutomation.devices[name] else {
                throw BrowserScripts.Failure("unknown device '\(name)'; use iphone, ipad, pixel or desktop")
            }
            setViewport(CGSize(width: device.width, height: device.height), fits: fits, device: name)
            userAgent = device.userAgent
        }
        return send(userAgent: userAgent, from: webView)
    }

    private func send(userAgent: String?, from webView: WKWebView) -> Bool {
        display.userAgent = userAgent
        let current = webView.customUserAgent.flatMap { $0.isEmpty ? nil : $0 }
        let reloads = current != userAgent && !isBlank
        webView.customUserAgent = userAgent
        if reloads { reload() }
        return reloads
    }

    /// A new web view shows as the last one did.
    func restoreDisplay(_ webView: WKWebView) {
        webView.pageZoom = zoom
        webView.customUserAgent = display.userAgent
        webView.appearance = display.appearance
    }

    func wireResponsiveBar() {
        responsiveBar.isHidden = true
        responsiveBar.onPreset = { [weak self] preset in self?.choose(preset) }
        responsiveBar.onSize = { [weak self] size in self?.setViewport(size, fits: true, device: self?.display.device) }
        responsiveBar.onRotate = { [weak self] in
            guard let self, let size = display.viewport else { return }
            setViewport(CGSize(width: size.height, height: size.width), fits: true, device: display.device)
        }
        responsiveBar.onClose = { [weak self] in self?.endResponsiveMode() }
        content.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(contentFrameChanged), name: NSView.frameDidChangeNotification,
                                               object: content)
    }

    @objc private func contentFrameChanged() { contentResized() }

    func choose(_ preset: BrowserViewportPreset) {
        guard let webView = ensureWebView() else { return }
        if BrowserAutomation.devices[preset.id] != nil {
            _ = try? emulate(device: preset.id, fits: true)
        } else {
            setViewport(preset.size, fits: true, device: preset.id)
            _ = send(userAgent: nil, from: webView)
        }
    }

    func endResponsiveMode() { _ = try? emulate(device: "desktop") }
}

/// A size responsive mode offers.
struct BrowserViewportPreset: Equatable {
    var id: String
    var title: String
    var size: CGSize

    /// The devices `tab browser set device` names, then plain window sizes.
    @MainActor static let all: [BrowserViewportPreset] = [("iphone", "iPhone"), ("pixel", "Pixel"), ("ipad", "iPad")].compactMap { id, title in
        BrowserAutomation.devices[id].map { BrowserViewportPreset(id: id, title: title, size: CGSize(width: $0.width, height: $0.height)) }
    } + [
        BrowserViewportPreset(id: "laptop", title: "Laptop", size: CGSize(width: 1280, height: 800)),
        BrowserViewportPreset(id: "wide", title: "Desktop", size: CGSize(width: 1920, height: 1080)),
    ]
}

/// The strip under the toolbar while the page has a fixed size: the preset,
/// the size, rotate, the scale it shows at, and close.
final class BrowserResponsiveBar: ThemedView {
    static let sizes = 100.0 ... 10_000.0

    var onPreset: ((BrowserViewportPreset) -> Void)?
    var onSize: ((CGSize) -> Void)?
    var onRotate: (() -> Void)?
    var onClose: (() -> Void)?

    private let preset = PopUp(items: [], selected: "custom", label: "Device")
    private let width = InsetTextField(value: "", label: "Page width", width: 58)
    private let height = InsetTextField(value: "", label: "Page height", width: 58)
    private let times = makeLabel("×", font: AppFont.footnote)
    private let scale = makeLabel("", font: AppFont.footnote)
    private let rotate = TextGlyphButton("Rotate", tooltip: "Swap width and height", font: AppFont.footnote)
    private let close = IconButton(.close, label: "Leave Responsive Mode")
    private var size = CGSize.zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        preset.setItems([PopUp.Item(id: "custom", title: "Custom")] + BrowserViewportPreset.all.map { PopUp.Item(id: $0.id, title: $0.title) },
                        selected: "custom")
        preset.onChange = { [weak self] id in
            guard let chosen = BrowserViewportPreset.all.first(where: { $0.id == id }) else { return }
            self?.onPreset?(chosen)
        }
        width.onCommit = { [weak self] _ in self?.commitSize() }
        height.onCommit = { [weak self] _ in self?.commitSize() }
        rotate.onPress = { [weak self] in self?.onRotate?() }
        close.onPress = { [weak self] in self?.onClose?() }
        let row = NSStackView(views: [preset, width, times, height, rotate, scale, NSView(), close])
        row.spacing = 6
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Metrics.headerHeight),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.gutter),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func themeDidChange() {
        times.textColor = theme.fgDim
        scale.textColor = theme.fgMuted
        needsDisplay = true
    }

    func update(_ display: BrowserDisplayState, zoom: Double) {
        guard let size = display.viewport else { return }
        self.size = size
        width.setSavedValue("\(Int(size.width))")
        height.setSavedValue("\(Int(size.height))")
        scale.stringValue = "\(Int((zoom * 100).rounded()))%"
        let known = display.device.flatMap { id in
            BrowserViewportPreset.all.first { $0.id == id && ($0.size == size || $0.size == CGSize(width: size.height, height: size.width)) }
        }
        preset.selectItem(at: known.flatMap { BrowserViewportPreset.all.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
    }

    private func commitSize() {
        guard let wide = Double(width.stringValue), let high = Double(height.stringValue),
              Self.sizes.contains(wide), Self.sizes.contains(high) else {
            width.setSavedValue("\(Int(size.width))")
            height.setSavedValue("\(Int(size.height))")
            NSSound.beep()
            return
        }
        onSize?(CGSize(width: wide.rounded(), height: high.rounded()))
    }

    override func draw(_ dirtyRect: NSRect) {
        theme.surface.setFill()
        bounds.fill()
        theme.border.setFill()
        NSRect(x: 0, y: bounds.height - Metrics.border, width: bounds.width, height: Metrics.border).fill()
    }
}
