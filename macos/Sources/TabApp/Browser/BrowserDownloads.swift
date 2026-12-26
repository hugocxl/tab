import AppKit
import TabCore
import WebKit

/// A file a pane downloads or downloaded.
@MainActor
final class BrowserDownloadItem {
    enum State: Equatable { case downloading, done, cancelled, failed(String) }

    let file: URL
    fileprivate(set) var state = State.downloading
    fileprivate(set) var download: WKDownload?
    fileprivate var observation: NSKeyValueObservation?
    fileprivate(set) var received: Int64 = 0
    /// Unknown when the site doesn't say.
    fileprivate(set) var total: Int64?

    init(file: URL, download: WKDownload?) {
        self.file = file
        self.download = download
    }

    var detail: String {
        func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        switch state {
        case .downloading: return total.map { "\(size(received)) of \(size($0))" } ?? size(received)
        case .done: return received > 0 ? size(received) : "Downloaded"
        case .cancelled: return "Cancelled"
        case .failed(let message): return "Failed: \(message)"
        }
    }

    var fraction: Double? { total.map { $0 > 0 ? min(Double(received) / Double($0), 1) : 0 } }
}

/// A pane's downloads since they were last dismissed, newest first.
@MainActor
final class BrowserDownloads {
    /// Finished downloads past this many leave the shelf; running ones stay.
    static let limit = 4

    private(set) var items: [BrowserDownloadItem] = []
    var onChange: (() -> Void)?

    func start(_ download: WKDownload, file: URL) {
        let item = BrowserDownloadItem(file: file, download: download)
        items.insert(item, at: 0)
        trim()
        let progress = download.progress
        item.observation = progress.observe(\.completedUnitCount) { [weak self, weak item] progress, _ in
            let received = progress.completedUnitCount, total = progress.totalUnitCount
            DispatchQueue.main.async {
                guard let self, let item, item.state == .downloading else { return }
                // A redraw per percent is enough; many small chunks arrive in between.
                let step = max((total > 0 ? total : 10_000_000) / 100, 1)
                let shows = item.received / step != received / step || (total > 0) != (item.total != nil)
                item.received = received
                item.total = total > 0 ? total : nil
                if shows { self.onChange?() }
            }
        }
        onChange?()
    }

    func finish(_ download: WKDownload, state: BrowserDownloadItem.State) {
        guard let item = items.first(where: { $0.download === download }), item.state == .downloading else { return }
        if state == .done { item.received = max(download.progress.completedUnitCount, item.received) }
        end(item, state)
    }

    func cancelled(_ item: BrowserDownloadItem) { end(item, .cancelled) }

    private func end(_ item: BrowserDownloadItem, _ state: BrowserDownloadItem.State) {
        item.state = state
        item.observation = nil
        item.download = nil
        trim()
        onChange?()
    }

    func dismiss(_ item: BrowserDownloadItem) {
        items.removeAll { $0 === item && $0.state != .downloading }
        onChange?()
    }

    private func trim() {
        var kept = 0
        items = items.filter { item in
            kept += 1
            return kept <= Self.limit || item.state == .downloading
        }
    }
}

/// The downloads under the toolbar, one row each, hidden when there are none.
final class BrowserDownloadShelf: ThemedView {
    var onCancel: ((BrowserDownloadItem) -> Void)?
    var onDismiss: ((BrowserDownloadItem) -> Void)?
    var onOpen: ((BrowserDownloadItem) -> Void)?
    private let rows = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        rows.orientation = .vertical
        rows.alignment = .width
        rows.spacing = 0
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)
        rows.pinEdges(to: self)
        isHidden = true
        setAccessibilityLabel("Downloads")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ items: [BrowserDownloadItem]) {
        isHidden = items.isEmpty
        let current = rows.arrangedSubviews.compactMap { $0 as? BrowserDownloadRow }
        if current.count == items.count, zip(current, items).allSatisfy({ $0.item === $1 }) {
            current.forEach { $0.update() }
            return
        }
        current.forEach { $0.removeFromSuperview() }
        for item in items {
            let row = BrowserDownloadRow(item)
            row.onCancel = { [weak self] in self?.onCancel?(item) }
            row.onDismiss = { [weak self] in self?.onDismiss?(item) }
            row.onOpen = { [weak self] in self?.onOpen?(item) }
            rows.addArrangedSubview(row)
        }
    }
}

final class BrowserDownloadRow: ThemedView {
    let item: BrowserDownloadItem
    var onCancel: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onOpen: (() -> Void)?
    private let name: NSTextField
    private let detail = makeLabel("", font: AppFont.footnote)
    private let bar = NSProgressIndicator()
    private let open = TextGlyphButton("Open", tooltip: "Open the file", font: AppFont.footnote)
    private let reveal = TextGlyphButton("Show in Finder", tooltip: "Show the file in Finder", font: AppFont.footnote)
    private let close = IconButton(.close, label: "Dismiss")

    init(_ item: BrowserDownloadItem) {
        self.item = item
        name = makeLabel(item.file.lastPathComponent, font: AppFont.body)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        name.lineBreakMode = .byTruncatingMiddle
        name.toolTip = item.file.lastPathComponent
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bar.style = .bar
        bar.controlSize = .small
        bar.minValue = 0
        bar.maxValue = 1
        bar.widthAnchor.constraint(equalToConstant: 90).isActive = true
        open.onPress = { [weak self] in self?.onOpen?() }
        reveal.onPress = { NSWorkspace.shared.activateFileViewerSelecting([item.file]) }
        close.onPress = { [weak self] in
            guard let self else { return }
            self.item.state == .downloading ? self.onCancel?() : self.onDismiss?()
        }
        let row = NSStackView(views: [name, detail, NSView(), bar, open, reveal, close])
        row.spacing = 8
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Metrics.headerHeight),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.gutter),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        update()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update() {
        detail.stringValue = item.detail
        detail.toolTip = item.detail
        let running = item.state == .downloading
        bar.isHidden = !running
        if running {
            bar.isIndeterminate = item.fraction == nil
            if let fraction = item.fraction { bar.doubleValue = fraction } else { bar.startAnimation(nil) }
        }
        open.isHidden = item.state != .done
        reveal.isHidden = item.state != .done
        close.toolTip = running ? "Cancel Download" : "Dismiss"
        close.setAccessibilityLabel(running ? "Cancel Download" : "Dismiss")
        themeDidChange()
    }

    override func themeDidChange() {
        name.textColor = theme.fg
        if case .failed = item.state { detail.textColor = theme.danger } else { detail.textColor = theme.fgMuted }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        theme.surface.setFill()
        bounds.fill()
        theme.border.setFill()
        NSRect(x: 0, y: bounds.height - Metrics.border, width: bounds.width, height: Metrics.border).fill()
    }
}

extension BrowserPaneController {
    func wireDownloads() {
        downloads.onChange = { [weak self] in
            guard let self else { return }
            downloadShelf.show(downloads.items)
        }
        downloadShelf.onDismiss = { [weak self] item in self?.downloads.dismiss(item) }
        downloadShelf.onCancel = { [weak self] item in self?.cancelDownload(item) }
        downloadShelf.onOpen = { [weak self] item in
            guard FileManager.default.fileExists(atPath: item.file.path), NSWorkspace.shared.open(item.file) else {
                self?.host?.showToast("Could not open \(item.file.lastPathComponent)", isError: true)
                return
            }
        }
    }

    private func cancelDownload(_ item: BrowserDownloadItem) {
        guard let download = item.download else { return }
        downloads.cancelled(item)
        if let id = agent.downloadIds.removeValue(forKey: ObjectIdentifier(download)) { agent.download(id, state: "cancelled") }
        download.cancel { _ in
            // What arrived of it, under the free name Tab chose for it.
            try? FileManager.default.removeItem(at: item.file)
        }
    }

    /// Marks a finished download as coming from the web, as other browsers
    /// do, so macOS checks it before Open runs it.
    nonisolated static func quarantine(_ file: URL, from source: String?) {
        var file = file
        guard (try? file.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties == nil else { return }
        var properties: [String: Any] = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
                                         kLSQuarantineAgentNameKey as String: "Tab"]
        if let source, let url = URL(string: source) { properties[kLSQuarantineDataURLKey as String] = url }
        var values = URLResourceValues()
        values.quarantineProperties = properties
        try? file.setResourceValues(values)
    }
}
