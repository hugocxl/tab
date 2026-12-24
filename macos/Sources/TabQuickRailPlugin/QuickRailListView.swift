import AppKit
import TabApp
import TabCore
import TabProtocol

/// One line of the list: a sidebar card, or one pane of a card with several.
enum QuickRailEntry: Equatable {
    case card(PluginCardSummary)
    case pane(PluginPaneSummary, card: PluginCardSummary)

    /// The native agent this line stands for, if any: a pane, or a card
    /// holding only that agent.
    var agent: PluginPaneSummary? {
        switch self {
        case .card(let card): return QuickRailStyle.soleAgent(card)
        case .pane(let pane, _): return pane.isNativeAgent ? pane : nil
        }
    }

    var key: String {
        switch self {
        case .card(let card): return "card:\(card.target)"
        case .pane(let pane, _): return "pane:\(pane.pane)"
        }
    }
}

/// Every sidebar card beside the rail, under the sidebar's sections, with
/// the panes of cards that hold several. In picking mode it asks which agent
/// gets a screenshot.
final class QuickRailListView: QuickRailSurface {
    enum Mode: Equatable {
        case browse
        /// Choosing the agent a screenshot goes to; only native agents can take it.
        case pick
    }

    static let width: CGFloat = 360
    private static let headerHeight: CGFloat = 38
    private static let cardHeight: CGFloat = 44
    private static let paneHeight: CGFloat = 30
    private static let sectionHeight: CGFloat = 24
    private static let footerHeight: CGFloat = 6
    static let maxHeight: CGFloat = 640

    /// Open the line: an agent in the floating chat, anything else in Tab.
    var onOpen: ((QuickRailEntry) -> Void)?
    var onReveal: ((QuickRailEntry) -> Void)?
    var onCapture: ((PluginPaneSummary) -> Void)?
    var onPick: ((PluginPaneSummary) -> Void)?
    var onCancel: (() -> Void)?

    private(set) var mode: Mode = .browse
    private let titleLabel = makeLabel("TABS", font: .systemFont(ofSize: 11, weight: .semibold))
    private let scroll = NSScrollView()
    private let document = FlippedContent()
    private let empty = makeLabel("", font: AppFont.body)
    private var layoutItems: [(view: NSView, height: CGFloat, topGap: CGFloat)] = []
    private var rows: [QuickRailRow] = []
    private var selected: Int? { didSet { updateSelection() } }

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
        addSubview(empty)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func colorsDidChange() {
        titleLabel.textColor = theme.fgMuted
        empty.textColor = theme.fgMuted
        for item in layoutItems { (item.view as? NSTextField)?.textColor = theme.fgDim }
    }

    func update(_ cards: [PluginCardSummary], mode: Mode) {
        let previous = selected.flatMap { $0 < rows.count ? rows[$0].entry.key : nil }
        self.mode = mode
        titleLabel.stringValue = mode == .pick ? "SEND SCREENSHOT TO…" : "TABS"
        layoutItems.forEach { $0.view.removeFromSuperview() }
        layoutItems = []
        rows = []
        let shown = mode == .pick ? cards.filter { $0.panes.contains(where: \.isNativeAgent) } : cards
        for (index, group) in QuickRailStyle.groups(shown).enumerated() {
            let header = makeLabel(group.name.uppercased(), font: .systemFont(ofSize: 10, weight: .semibold))
            header.textColor = theme.fgDim
            header.lineBreakMode = .byTruncatingTail
            add(header, height: Self.sectionHeight, topGap: index == 0 ? 0 : 4)
            for card in group.cards {
                add(row(.card(card)), height: Self.cardHeight)
                guard card.panes.count > 1 else { continue }
                for pane in card.panes where mode == .browse || pane.isNativeAgent {
                    add(row(.pane(pane, card: card)), height: Self.paneHeight)
                }
            }
        }
        empty.isHidden = !shown.isEmpty
        empty.stringValue = mode == .pick ? "No agent can take a screenshot. Open an agent pane in Tab first." : "No tabs are open."
        let enabled = rows.indices.filter { rows[$0].isEnabled }
        selected = previous.flatMap { key in rows.firstIndex { $0.entry.key == key } } ?? enabled.first
        needsLayout = true
    }

    private func row(_ entry: QuickRailEntry) -> QuickRailRow {
        let row = QuickRailRow(entry: entry, picking: mode == .pick)
        row.onOpen = { [weak self] in self?.activate(entry) }
        row.onReveal = { [weak self] in self?.onReveal?(entry) }
        row.onCapture = { [weak self] in if let agent = entry.agent { self?.onCapture?(agent) } }
        rows.append(row)
        return row
    }

    private func add(_ view: NSView, height: CGFloat, topGap: CGFloat = 0) {
        document.addSubview(view)
        layoutItems.append((view, height, topGap))
    }

    /// The height the list wants, capped to `maxHeight`.
    var preferredHeight: CGFloat {
        let content = layoutItems.reduce(0) { $0 + $1.height + $1.topGap }
        return min(Self.headerHeight + max(content, 64) + Self.footerHeight, Self.maxHeight)
    }

    private func activate(_ entry: QuickRailEntry) {
        if mode == .pick {
            guard let agent = entry.agent else { NSSound.beep(); return }
            onPick?(agent)
        } else {
            onOpen?(entry)
        }
    }

    private func updateSelection() {
        for (index, row) in rows.enumerated() { row.isSelected = index == selected }
        if let selected, selected < rows.count { document.scrollToVisible(rows[selected].frame) }
    }

    override func layout() {
        super.layout()
        let inset: CGFloat = 14
        let titleHeight = titleLabel.intrinsicContentSize.height
        titleLabel.frame = CGRect(x: inset, y: ((Self.headerHeight - titleHeight) / 2).rounded(),
                                  width: bounds.width - 2 * inset, height: titleHeight)
        scroll.frame = CGRect(x: 0, y: Self.headerHeight, width: bounds.width,
                              height: max(bounds.height - Self.headerHeight - Self.footerHeight, 0))
        var y: CGFloat = 0
        for item in layoutItems {
            y += item.topGap
            if item.view is NSTextField {
                item.view.frame = CGRect(x: inset, y: y + 6, width: bounds.width - 2 * inset, height: 14)
            } else {
                item.view.frame = CGRect(x: 6, y: y, width: bounds.width - 12, height: item.height)
            }
            y += item.height
        }
        document.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: max(y, scroll.contentSize.height))
        let emptyHeight = empty.intrinsicContentSize.height
        empty.frame = CGRect(x: inset, y: Self.headerHeight + 20, width: bounds.width - 2 * inset, height: emptyHeight)
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    private func step(_ delta: Int) {
        let enabled = rows.indices.filter { rows[$0].isEnabled }
        guard !enabled.isEmpty else { return }
        guard let selected, let at = enabled.firstIndex(of: selected) else {
            self.selected = delta > 0 ? enabled.first : enabled.last
            return
        }
        self.selected = enabled[min(max(at + delta, 0), enabled.count - 1)]
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: step(1) // down
        case 126: step(-1) // up
        case 36, 76: // return, enter
            if let selected, selected < rows.count { activate(rows[selected].entry) }
        case 53: // escape
            onCancel?()
        default:
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "o",
               let selected, selected < rows.count {
                onReveal?(rows[selected].entry)
            } else {
                super.keyDown(with: event)
            }
        }
    }
}

private final class FlippedContent: NSView {
    override var isFlipped: Bool { true }
}

/// A card or pane line: status dot, glyph, title and status, and its
/// actions on the right.
private final class QuickRailRow: ThemedView {
    let entry: QuickRailEntry
    var onOpen: (() -> Void)?
    var onReveal: (() -> Void)?
    var onCapture: (() -> Void)?
    var isSelected = false { didSet { if isSelected != oldValue { applyColors() } } }
    let isEnabled: Bool

    private let dot = NSView(frame: CGRect(x: 0, y: 0, width: 7, height: 7))
    private let glyph = NSImageView()
    private let titleLabel: NSTextField
    private let subtitleLabel: NSTextField?
    private var buttons: [IconButton] = []
    private var hovered = false { didSet { if hovered != oldValue { applyColors() } } }
    private var isPane: Bool { if case .pane = entry { return true } else { return false } }

    init(entry: QuickRailEntry, picking: Bool) {
        self.entry = entry
        isEnabled = !picking || entry.agent != nil
        switch entry {
        case .card(let card):
            titleLabel = makeLabel(card.title, font: .systemFont(ofSize: 13, weight: .semibold))
            subtitleLabel = makeLabel(QuickRailStyle.subtitle(card), font: .systemFont(ofSize: 11))
        case .pane(let pane, _):
            let status = pane.status == .idle ? "" : "  ·  " + QuickRailStyle.label(pane.status)
            titleLabel = makeLabel(pane.title + status, font: .systemFont(ofSize: 12))
            subtitleLabel = nil
        }
        super.init(frame: .zero)
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel?.lineBreakMode = .byTruncatingTail
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        glyph.imageScaling = .scaleProportionallyDown
        for view in [dot, glyph, titleLabel] as [NSView] { addSubview(view) }
        if let subtitleLabel { addSubview(subtitleLabel) }
        if !picking {
            if entry.agent != nil {
                buttons.append(IconButton(.image, label: "Screenshot to This Agent") { [weak self] in self?.onCapture?() })
            }
            buttons.append(IconButton(.externalLink, label: "Show in Tab") { [weak self] in self?.onReveal?() })
            buttons.forEach(addSubview)
        }
        onColorsChange = { [weak self] in self?.applyColors() }
        applyColors()
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(titleLabel.stringValue)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var status: PluginActivityStatus {
        switch entry {
        case .card(let card): return card.status
        case .pane(let pane, _): return pane.status
        }
    }

    private func applyColors() {
        layer?.backgroundColor = (isSelected || hovered) && isEnabled ? theme.hover.cgColor : NSColor.clear.cgColor
        dot.isHidden = status == .idle
        dot.layer?.backgroundColor = QuickRailStyle.color(status, theme: theme).cgColor
        titleLabel.textColor = isEnabled ? (isPane ? theme.fgMuted : theme.fg) : theme.fgDim
        subtitleLabel?.textColor = status == .blocked ? theme.warning : theme.fgMuted
        switch entry {
        case .card(let card): glyph.image = card.image(size: 18, theme: theme)
        case .pane(let pane, _): glyph.image = pane.image(size: 14, theme: theme)
        }
        glyph.alphaValue = isEnabled ? 1 : 0.45
        buttons.forEach { $0.isHidden = !(hovered || isSelected) }
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        let indent: CGFloat = isPane ? 26 : 0
        dot.frame = CGRect(x: 6 + indent, y: (height - 7) / 2, width: 7, height: 7)
        let glyphSide: CGFloat = isPane ? 14 : 18
        glyph.frame = CGRect(x: 18 + indent, y: (height - glyphSide) / 2, width: glyphSide, height: glyphSide)
        var trailing = bounds.width - 6
        for button in buttons.reversed() {
            trailing -= 24
            button.frame = CGRect(x: trailing, y: (height - 24) / 2, width: 24, height: 24)
            trailing -= 2
        }
        let x = glyph.frame.maxX + 9
        let width = max(trailing - x - 4, 0)
        if let subtitleLabel {
            titleLabel.frame = CGRect(x: x, y: 6, width: width, height: 17)
            subtitleLabel.frame = CGRect(x: x, y: 23, width: width, height: 15)
        } else {
            let titleHeight = titleLabel.intrinsicContentSize.height
            titleLabel.frame = CGRect(x: x, y: ((height - titleHeight) / 2).rounded(), width: width, height: titleHeight)
        }
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onOpen?()
    }
}
