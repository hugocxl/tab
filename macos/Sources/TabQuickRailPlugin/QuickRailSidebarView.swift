import AppKit
import TabApp
import TabCore
import TabProtocol

/// The quick sidebar: every sidebar card, drawn as the sidebar draws it,
/// under the sidebar's sections, in a glass panel on the screen's edge. The
/// card under the pointer is the one previewed beside it; a click opens it
/// in Tab. In picking mode it asks which agent gets a screenshot.
final class QuickRailSidebarView: QuickRailSurface {
    enum Mode: Equatable {
        case browse
        /// Choosing the agent a screenshot goes to; only cards with a native agent show.
        case pick
    }

    static let width: CGFloat = 300
    private static let headerHeight: CGFloat = 34
    private static let sectionHeight: CGFloat = 24
    private static let inset: CGFloat = 6
    private static let cardGap: CGFloat = 2

    /// A card was chosen with the arrow keys.
    var onHover: ((PluginCardSummary?) -> Void)?
    /// A card was clicked, or chosen with Return.
    var onOpen: ((PluginCardSummary) -> Void)?
    /// One of a card's pane rows was clicked.
    var onOpenPane: ((PaneId, PluginCardSummary) -> Void)?
    var onCancel: (() -> Void)?

    private(set) var mode: Mode = .browse
    private let titleLabel = makeLabel("", font: .systemFont(ofSize: 11, weight: .semibold))
    private let scroll = NSScrollView()
    private let document = FlippedDocument()
    private let empty = makeLabel("", font: AppFont.body)
    private var sections: [NSTextField] = []
    private var cardViews: [PluginCardView] = []
    private var contentHeight: CGFloat = 0
    /// The card shown as current: under the pointer, chosen with the arrows, or previewed.
    private(set) var highlighted: SidebarListing.Target? {
        didSet { for view in cardViews { view.isHighlighted = view.card.target == highlighted } }
    }

    init() {
        super.init(style: .screenPanel)
        addSubview(titleLabel)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = document
        addSubview(scroll)
        empty.alignment = .center
        empty.lineBreakMode = .byWordWrapping
        empty.maximumNumberOfLines = 3
        addSubview(empty)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func colorsDidChange() {
        titleLabel.textColor = theme.fgMuted
        empty.textColor = theme.fgMuted
        for section in sections { section.textColor = theme.fgDim }
    }

    func update(_ cards: [PluginCardSummary], mode: Mode) {
        self.mode = mode
        titleLabel.stringValue = mode == .pick ? "SEND SCREENSHOT TO…" : "TABS"
        sections.forEach { $0.removeFromSuperview() }
        cardViews.forEach { $0.removeFromSuperview() }
        sections = []
        cardViews = []
        let shown = mode == .pick ? cards.filter { QuickRailStyle.agent(of: $0) != nil } : cards
        for group in QuickRailStyle.groups(shown) {
            let header = makeLabel(group.name.uppercased(), font: .systemFont(ofSize: 10, weight: .semibold))
            header.textColor = theme.fgDim
            header.lineBreakMode = .byTruncatingTail
            document.addSubview(header)
            sections.append(header)
            for card in group.cards {
                let view = PluginCardView(card: card, theme: theme)
                view.onClick = { [weak self] in self?.onOpen?(card) }
                view.onPaneClick = { [weak self] pane in self?.onOpenPane?(pane, card) }
                view.isHighlighted = card.target == highlighted
                document.addSubview(view)
                cardViews.append(view)
            }
        }
        if let highlighted, !shown.contains(where: { $0.target == highlighted }) { self.highlighted = nil }
        empty.isHidden = !shown.isEmpty
        empty.stringValue = mode == .pick ? "No agent can take a screenshot. Open an agent pane in Tab first." : "No tabs are open."
        layoutDocument()
        needsLayout = true
    }

    func highlight(_ target: SidebarListing.Target?) {
        highlighted = target
        if let view = cardViews.first(where: { $0.card.target == target }) { document.scrollToVisible(view.frame) }
    }

    /// The height the panel wants, before the screen caps it.
    var preferredHeight: CGFloat {
        Self.headerHeight + max(contentHeight, 64) + Self.inset
    }

    /// Where `target`'s card sits, in screen coordinates.
    func screenFrame(of target: SidebarListing.Target) -> CGRect? {
        guard let view = cardViews.first(where: { $0.card.target == target }), let window else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    private func layoutDocument() {
        let width = Self.width - 2 * Self.inset
        var y: CGFloat = 0
        var cardIndex = 0
        var sectionIndex = 0
        for group in QuickRailStyle.groups(cardViews.map(\.card)) {
            if sectionIndex < sections.count {
                sections[sectionIndex].frame = CGRect(x: 10, y: y + 7, width: width - 12, height: 14)
                sectionIndex += 1
                y += Self.sectionHeight
            }
            for _ in group.cards {
                let view = cardViews[cardIndex]
                let height = view.height(forWidth: width)
                view.frame = CGRect(x: Self.inset, y: y, width: width, height: height)
                y += height + Self.cardGap
                cardIndex += 1
            }
            y += 4
        }
        contentHeight = y
    }

    override func layout() {
        super.layout()
        let titleHeight = titleLabel.intrinsicContentSize.height
        titleLabel.frame = CGRect(x: 16, y: ((Self.headerHeight - titleHeight) / 2).rounded(), width: bounds.width - 32, height: titleHeight)
        scroll.frame = CGRect(x: 0, y: Self.headerHeight, width: bounds.width, height: max(bounds.height - Self.headerHeight - Self.inset, 0))
        document.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: max(contentHeight, scroll.contentSize.height))
        let emptyHeight = empty.intrinsicContentSize.height * 2
        empty.frame = CGRect(x: 16, y: Self.headerHeight + 16, width: bounds.width - 32, height: emptyHeight)
    }

    // MARK: Pointer

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The card under `point`, in screen coordinates.
    func card(atScreen point: CGPoint) -> PluginCardSummary? {
        guard let window else { return nil }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        guard scroll.frame.contains(local) else { return nil }
        let inDocument = document.convert(window.convertPoint(fromScreen: point), from: nil)
        return cardViews.first { $0.frame.insetBy(dx: 0, dy: -Self.cardGap / 2).contains(inDocument) }?.card
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    private func step(_ delta: Int) {
        let targets = cardViews.map(\.card.target)
        guard !targets.isEmpty else { return }
        let next: Int
        if let highlighted, let at = targets.firstIndex(of: highlighted) {
            next = min(max(at + delta, 0), targets.count - 1)
        } else {
            next = delta > 0 ? 0 : targets.count - 1
        }
        highlight(targets[next])
        onHover?(cardViews[next].card)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: step(1) // down
        case 126: step(-1) // up
        case 36, 76: // return, enter
            if let card = cardViews.first(where: { $0.card.target == highlighted })?.card { onOpen?(card) }
        case 53: // escape
            onCancel?()
        default:
            super.keyDown(with: event)
        }
    }
}

private final class FlippedDocument: NSView {
    override var isFlipped: Bool { true }
}
