import AppKit
import TabCore

/// The pane beside a project's coordinator that always shows its threads, drawn as the split
/// layout draws a pane card. It fills its column: the split layout keeps the gap before it, and
/// it keeps the one after it. The left edge resizes it.
final class ProjectThreadsPane: ThemedView {
    var content: NSView? {
        didSet {
            guard content !== oldValue else { return }
            oldValue?.removeFromSuperview()
            if let content { card.addSubview(content) }
            needsLayout = true
        }
    }

    /// Whether the thread it shows has the keyboard, as a pane card's `isActive`.
    var isActive = false {
        didSet { if isActive != oldValue { needsDisplay = true } }
    }

    /// Whether the right sidebar is open after it; compact panes keep the gutter from it.
    var besideSidebar = false {
        didSet {
            guard besideSidebar != oldValue else { return }
            needsLayout = true
            needsDisplay = true
        }
    }

    /// The live width while the edge is dragged, then `nil` on release.
    var onResize: ((CGFloat?) -> Void)?

    private let card = FlippedView()
    private let glass = GlassView(style: .pane)
    private let handle = PanelResizeHandle()
    private let leadingLine = NSView()
    private let trailingLine = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        card.wantsLayer = true
        card.layer?.masksToBounds = true
        card.layer?.cornerCurve = .continuous
        card.addSubview(glass)
        for view in [leadingLine, trailingLine] { view.wantsLayer = true }
        for view in [card, leadingLine, trailingLine, handle] as [NSView] { addSubview(view) }
        handle.onBegin = { [weak self] in self?.handle.startWidth = self?.frame.width ?? 0 }
        handle.onDrag = { [weak self] delta in
            guard let self else { return }
            self.onResize?(delta.map {
                min(max(self.handle.startWidth - $0, RightPanelMetrics.minimumWidth), RightPanelMetrics.maximumWidth)
            })
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var redrawsOnKeyChange: Bool { true }

    override func updateLayer() {
        glass.isHidden = !theme.glassPanes
        glass.appearance = theme.nsAppearance
        glass.apply(theme.paneGlass(isKey: window?.isKeyWindow ?? true, isActive: isActive))
        glass.cornerRadius = theme.compactPanes ? 0 : Metrics.cardRadius
        card.layer?.backgroundColor = theme.paneBackground.cgColor
        card.layer?.borderWidth = theme.glassPanes || theme.compactPanes ? 0 : Metrics.border
        card.layer?.cornerRadius = theme.compactPanes ? 0 : Metrics.cardRadius
        card.layer?.borderColor = theme.cardBorder.cgColor
        for line in [leadingLine, trailingLine] { line.layer?.backgroundColor = theme.cardBorder.cgColor }
        leadingLine.isHidden = !theme.compactPanes
        trailingLine.isHidden = !theme.compactPanes || !besideSidebar
    }

    override func themeDidChange() {
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let gutter = Metrics.gutter
        if theme.compactPanes {
            let trailing = besideSidebar ? gutter + 1 : 0
            card.frame = CGRect(x: 1, y: 0, width: max(bounds.width - 1 - trailing, 0), height: bounds.height)
        } else {
            card.frame = CGRect(x: 0, y: gutter, width: max(bounds.width - gutter, 0), height: max(bounds.height - 2 * gutter, 0))
        }
        leadingLine.frame = CGRect(x: 0, y: 0, width: 1, height: bounds.height)
        trailingLine.frame = CGRect(x: card.frame.maxX, y: 0, width: 1, height: bounds.height)
        glass.frame = card.bounds
        content?.frame = card.bounds
        handle.frame = CGRect(x: 0, y: 0, width: 5, height: bounds.height)
    }
}
