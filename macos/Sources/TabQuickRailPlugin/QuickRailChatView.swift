import AppKit
import TabApp
import TabCore

/// The floating chat: one agent's real conversation, borrowed from its pane,
/// under a header with its title and buttons to attach a screenshot, open it
/// in Tab and close. Drag the header to move the window; drag its edges to
/// resize it.
final class QuickRailChatView: QuickRailSurface {
    static let defaultSize = CGSize(width: 460, height: 600)
    static let minimumSize = CGSize(width: 340, height: 320)
    private static let headerHeight: CGFloat = 38

    var onCapture: (() -> Void)?
    var onReveal: (() -> Void)?
    var onClose: (() -> Void)?

    private let logo = NSImageView()
    private let titleLabel = makeLabel("", font: .systemFont(ofSize: 13, weight: .semibold))
    private let captureButton = IconButton(.image, label: "Attach a Screenshot")
    private let revealButton = IconButton(.externalLink, label: "Open in Tab")
    private let closeButton = IconButton(.close, label: "Close")
    private let body = NSView()
    private var content: NSView?
    private var pane: PluginPaneSummary?
    private var dragStart: (mouse: CGPoint, origin: CGPoint)?

    init() {
        super.init(style: .screenPanel)
        logo.imageScaling = .scaleProportionallyDown
        titleLabel.lineBreakMode = .byTruncatingTail
        captureButton.onPress = { [weak self] in self?.onCapture?() }
        revealButton.onPress = { [weak self] in self?.onReveal?() }
        closeButton.onPress = { [weak self] in self?.onClose?() }
        body.wantsLayer = true
        body.layer?.masksToBounds = true
        for view in [logo, titleLabel, captureButton, revealButton, closeButton, body] as [NSView] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func colorsDidChange() {
        titleLabel.textColor = theme.fg
        updateLogo()
    }

    /// Shows `view`, the agent pane's content, in the body.
    func show(_ view: NSView, pane: PluginPaneSummary, group: String) {
        if content !== view {
            if let content, content.superview === body { content.removeFromSuperview() }
            content = view
            body.addSubview(view)
        }
        update(pane, group: group)
        needsLayout = true
    }

    func update(_ pane: PluginPaneSummary, group: String) {
        self.pane = pane
        titleLabel.stringValue = pane.title
        titleLabel.toolTip = "\(pane.title) — \(group)"
        updateLogo()
    }

    private func updateLogo() {
        logo.image = pane?.image(size: 16, theme: theme)
    }

    override func layout() {
        super.layout()
        let height = Self.headerHeight
        logo.frame = CGRect(x: 14, y: (height - 16) / 2, width: 16, height: 16)
        var x = bounds.width - 10
        for button in [closeButton, revealButton, captureButton] {
            x -= 24
            button.frame = CGRect(x: x, y: (height - 24) / 2, width: 24, height: 24)
            x -= 2
        }
        let titleHeight = titleLabel.intrinsicContentSize.height
        titleLabel.frame = CGRect(x: 38, y: ((height - titleHeight) / 2).rounded(), width: max(x - 44, 0), height: titleHeight)
        body.frame = CGRect(x: 0, y: height, width: bounds.width, height: max(bounds.height - height, 0))
        content?.frame = body.bounds.insetBy(dx: 6, dy: 0).offsetBy(dx: 0, dy: 0)
    }

    // MARK: Moving

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard point.y < Self.headerHeight, let window else { return super.mouseDown(with: event) }
        dragStart = (NSEvent.mouseLocation, window.frame.origin)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart, let window else { return super.mouseDragged(with: event) }
        let mouse = NSEvent.mouseLocation
        window.setFrameOrigin(CGPoint(x: dragStart.origin.x + mouse.x - dragStart.mouse.x,
                                      y: dragStart.origin.y + mouse.y - dragStart.mouse.y))
    }

    override func mouseUp(with event: NSEvent) {
        if dragStart == nil { super.mouseUp(with: event) }
        dragStart = nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
