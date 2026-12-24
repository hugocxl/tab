import AppKit
import TabApp
import TabCore
import TabProtocol

/// A tab as Tab's window shows it, compressed: its panes, live, in their
/// split layout under slim headers, in a glass panel beside the quick
/// sidebar. Pane content is borrowed from Tab's window while shown, so a
/// click in a pane types into the real terminal or agent.
final class QuickRailPreviewView: QuickRailSurface {
    private static let headerHeight: CGFloat = 36
    private static let paneHeaderHeight: CGFloat = 22
    private static let inset: CGFloat = 8
    private static let gutter: CGFloat = 6

    var onReveal: ((PluginCardSummary) -> Void)?
    var onRevealPane: ((PaneId) -> Void)?
    var onCapture: ((PluginPaneSummary) -> Void)?
    var onClose: (() -> Void)?
    /// Borrows a pane's content; `nil` when it can't be shown here.
    var borrow: ((PaneId) -> FloatingPaneLease?)?

    private(set) var card: PluginCardSummary?
    private let glyph = NSImageView()
    private let titleLabel = makeLabel("", font: .systemFont(ofSize: 13, weight: .semibold))
    private let subtitleLabel = makeLabel("", font: .systemFont(ofSize: 11))
    private let captureButton = IconButton(.image, label: "Screenshot to This Agent")
    private let revealButton = IconButton(.externalLink, label: "Open in Tab")
    private let closeButton = IconButton(.close, label: "Close")
    private let message = makeLabel("", font: AppFont.body)
    private var cells: [PaneId: QuickRailPaneCell] = [:]
    private var leases: [PaneId: FloatingPaneLease] = [:]

    init() {
        super.init(style: .screenPanel)
        glyph.imageScaling = .scaleProportionallyDown
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.lineBreakMode = .byTruncatingTail
        message.alignment = .center
        captureButton.onPress = { [weak self] in
            guard let self, let card = self.card, let agent = self.agent(in: card) else { return }
            self.onCapture?(agent)
        }
        revealButton.onPress = { [weak self] in
            guard let self, let card = self.card else { return }
            self.onReveal?(card)
        }
        closeButton.onPress = { [weak self] in self?.onClose?() }
        for view in [glyph, titleLabel, subtitleLabel, captureButton, revealButton, closeButton, message] as [NSView] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func colorsDidChange() {
        titleLabel.textColor = theme.fg
        subtitleLabel.textColor = card?.status == .blocked ? theme.warning : theme.fgMuted
        message.textColor = theme.fgMuted
        glyph.image = card?.image(size: 18, theme: theme)
        for cell in cells.values { cell.theme = theme }
    }

    /// The panes `card` lays out, in reading order.
    static func panes(of card: PluginCardSummary) -> [PaneId] {
        guard !card.isOffline, let layout = card.layout else { return [] }
        return layout.leaves
    }

    /// The native agent laid out in `card`, which a screenshot goes to.
    private func agent(in card: PluginCardSummary) -> PluginPaneSummary? {
        let shown = Set(Self.panes(of: card))
        let agents = card.panes.filter { $0.isNativeAgent && shown.contains($0.pane) }
        return agents.max { $0.status.urgency < $1.status.urgency } ?? agents.first
    }

    /// Shows `card`'s tab, borrowing panes it newly lays out and handing back
    /// those it no longer does.
    func show(_ card: PluginCardSummary) {
        self.card = card
        let wanted = Self.panes(of: card)
        let keep = Set(wanted)
        for (pane, lease) in leases where !keep.contains(pane) {
            leases[pane] = nil
            lease.onEnd = nil
            lease.end()
        }
        for (pane, cell) in cells where !keep.contains(pane) {
            cell.removeFromSuperview()
            cells[pane] = nil
        }
        for pane in wanted {
            let cell = cells[pane] ?? {
                let cell = QuickRailPaneCell(pane: pane)
                cell.theme = theme
                cell.onReveal = { [weak self] in self?.onRevealPane?(pane) }
                cells[pane] = cell
                addSubview(cell)
                return cell
            }()
            if leases[pane] == nil, let lease = borrow?(pane) {
                leases[pane] = lease
                lease.onEnd = { [weak self, weak lease] in
                    guard let self, let lease, self.leases[pane] === lease else { return }
                    self.leases[pane] = nil
                    self.cells[pane]?.content = nil
                }
                cell.content = lease.view
            }
            cell.update(card.panes.first { $0.pane == pane })
            // A lone pane is what the panel's own header already names.
            cell.showsHeader = wanted.count > 1
        }
        titleLabel.stringValue = card.title
        subtitleLabel.stringValue = QuickRailStyle.subtitle(card)
        captureButton.isHidden = agent(in: card) == nil
        message.isHidden = !wanted.isEmpty
        message.stringValue = card.isOffline ? "Not connected." : card.layout == nil ? "Click to open the project in Tab." : "No panes open."
        colorsDidChange()
        needsLayout = true
    }

    /// Hands every pane back to Tab's window.
    func clear() {
        for lease in leases.values {
            lease.onEnd = nil
            lease.end()
        }
        leases = [:]
        cells.values.forEach { $0.removeFromSuperview() }
        cells = [:]
        card = nil
    }

    /// Gives the keyboard to the pane's content: `pane`, else the card's agent.
    func focus(_ pane: PaneId? = nil) {
        guard let card else { return }
        let target = pane ?? agent(in: card)?.pane ?? Self.panes(of: card).first
        if let target { leases[target]?.focusContent() }
    }

    /// The panel size for `card` on a screen with `visible` room.
    static func size(for card: PluginCardSummary, room: CGSize) -> CGSize {
        let count = panes(of: card).count
        guard count > 0 else { return CGSize(width: min(420, room.width), height: 160) }
        let width = count == 1 ? min(max(room.width * 0.42, 520), 780) : min(max(room.width * 0.62, 680), 1280)
        let height = min(max(room.height * 0.74, 420), 900)
        return CGSize(width: min(width, room.width), height: min(height, room.height))
    }

    override func layout() {
        super.layout()
        let header = Self.headerHeight
        glyph.frame = CGRect(x: 14, y: (header - 18) / 2, width: 18, height: 18)
        var x = bounds.width - 8
        for button in [closeButton, revealButton, captureButton] where !button.isHidden {
            x -= 24
            button.frame = CGRect(x: x, y: (header - 24) / 2, width: 24, height: 24)
            x -= 2
        }
        let textX: CGFloat = 40
        let titleWidth = min(ceil(titleLabel.attributedStringValue.size().width) + 4, max(x - textX - 8, 0) * 0.7)
        let titleHeight = titleLabel.intrinsicContentSize.height
        titleLabel.frame = CGRect(x: textX, y: ((header - titleHeight) / 2).rounded(), width: titleWidth, height: titleHeight)
        let subtitleHeight = subtitleLabel.intrinsicContentSize.height
        let subtitleX = titleLabel.frame.maxX + 8
        subtitleLabel.frame = CGRect(x: subtitleX, y: ((header - subtitleHeight) / 2).rounded() + 1,
                                     width: max(x - subtitleX - 6, 0), height: subtitleHeight)
        let body = CGRect(x: Self.inset, y: header, width: max(bounds.width - 2 * Self.inset, 0),
                          height: max(bounds.height - header - Self.inset, 0))
        let messageHeight = message.intrinsicContentSize.height
        message.frame = CGRect(x: body.minX, y: body.midY - messageHeight / 2, width: body.width, height: messageHeight)
        guard let layout = card?.layout else { return }
        let scale = window?.backingScaleFactor ?? 2
        for (pane, frame) in SplitGeometry.frames(layout, in: body, scale: scale, gutter: Self.gutter) {
            cells[pane]?.frame = frame
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// One pane in the preview: a slim header with its glyph, title and status,
/// over its live content. Clicking the header opens the pane in Tab.
final class QuickRailPaneCell: ThemedView {
    static let headerHeight: CGFloat = 22
    let pane: PaneId
    var onReveal: (() -> Void)?
    var content: NSView? {
        didSet {
            guard content !== oldValue else { return }
            if let oldValue, oldValue.superview === body { oldValue.removeFromSuperview() }
            if let content { body.addSubview(content) }
            placeholder.isHidden = content != nil
            needsLayout = true
        }
    }

    var showsHeader = true {
        didSet {
            guard showsHeader != oldValue else { return }
            for view in [glyph, titleLabel, dot] as [NSView] { view.isHidden = !showsHeader }
            needsLayout = true
        }
    }

    private let glyph = NSImageView()
    private let titleLabel = makeLabel("", font: .systemFont(ofSize: 11, weight: .medium))
    private let dot = NSView(frame: CGRect(x: 0, y: 0, width: 7, height: 7))
    private let body = FlippedBody()
    private let placeholder = makeLabel("Shown elsewhere", font: AppFont.small)
    private var summary: PluginPaneSummary?

    init(pane: PaneId) {
        self.pane = pane
        super.init(frame: .zero)
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        glyph.imageScaling = .scaleProportionallyDown
        titleLabel.lineBreakMode = .byTruncatingTail
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        body.wantsLayer = true
        body.layer?.masksToBounds = true
        placeholder.alignment = .center
        addSubview(body)
        addSubview(glyph)
        addSubview(titleLabel)
        addSubview(dot)
        addSubview(placeholder)
        onColorsChange = { [weak self] in self?.applyColors() }
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(_ summary: PluginPaneSummary?) {
        self.summary = summary
        titleLabel.stringValue = summary?.title ?? ""
        toolTip = summary.map { "\($0.title)\n\(QuickRailStyle.subtitle($0))\nClick the title to open it in Tab." }
        applyColors()
    }

    private func applyColors() {
        layer?.backgroundColor = theme.paneBackground.withAlphaComponent(theme.glassPanes ? 0 : 0.92).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = theme.fg(alpha: 0.08).cgColor
        titleLabel.textColor = theme.fgMuted
        placeholder.textColor = theme.fgDim
        glyph.image = summary?.image(size: 13, theme: theme)
        let status = summary?.status ?? .idle
        dot.isHidden = status == .idle
        dot.layer?.backgroundColor = QuickRailStyle.color(status, theme: theme).cgColor
    }

    override func layout() {
        super.layout()
        let height = showsHeader ? Self.headerHeight : 0
        glyph.frame = CGRect(x: 8, y: (height - 13) / 2, width: 13, height: 13)
        dot.frame = CGRect(x: bounds.width - 15, y: (height - 7) / 2, width: 7, height: 7)
        let titleHeight = titleLabel.intrinsicContentSize.height
        titleLabel.frame = CGRect(x: 27, y: ((height - titleHeight) / 2).rounded(), width: max(bounds.width - 27 - 22, 0), height: titleHeight)
        body.frame = CGRect(x: 0, y: height, width: bounds.width, height: max(bounds.height - height, 0))
        content?.frame = body.bounds
        let placeholderHeight = placeholder.intrinsicContentSize.height
        placeholder.frame = CGRect(x: 0, y: body.frame.midY - placeholderHeight / 2, width: bounds.width, height: placeholderHeight)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if showsHeader, point.y < Self.headerHeight, bounds.contains(point) { onReveal?() }
    }
}

private final class FlippedBody: NSView {
    override var isFlipped: Bool { true }
}
