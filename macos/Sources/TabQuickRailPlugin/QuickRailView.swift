import AppKit
import QuartzCore
import TabApp
import TabCore

/// What a spot on the rail does when clicked.
enum QuickRailItem: Equatable {
    case card(SidebarListing.Target)
    case more
    case list
    case capture
}

/// The rail on one screen's edge: a capsule with an icon per sidebar card
/// (its lead pane's glyph, with a dot when it is busy or waiting), and a
/// capsule of buttons below it (every tab, screenshot to an agent). Drag
/// either capsule's background to move the rail along the edge.
final class QuickRailView: ThemedView {
    static let width: CGFloat = 36
    static let margin: CGFloat = 6
    private static let cardPitch: CGFloat = 30
    private static let buttonPitch: CGFloat = 32
    private static let capsulePadding: CGFloat = 4
    private static let capsuleGap: CGFloat = 8
    private static let iconSide: CGFloat = 18
    static let maxCards = 10

    var onActivate: ((QuickRailItem) -> Void)?
    /// The rail was dragged to a new center, in screen coordinates.
    var onMove: ((CGFloat) -> Void)?
    var onMoveEnded: (() -> Void)?

    private let cardsCapsule = QuickRailSurface(style: .screenEdgeCapsule)
    private let buttonsCapsule = QuickRailSurface(style: .screenEdgeCapsule)
    private var cards: [PluginCardSummary] = []
    private var cardIcons: [NSImageView] = []
    private var badges: [NSView] = []
    private let moreLabel = makeLabel("", font: .systemFont(ofSize: 10, weight: .semibold))
    private var items: [(item: QuickRailItem, frame: CGRect, tooltip: String)] = []
    private let buttonIcons: [(QuickRailItem, AppIcon, String)] = [
        (.list, .viewList, "All Tabs"),
        (.capture, .image, "Screenshot to an Agent"),
    ]
    private var buttonViews: [NSImageView] = []
    private var hovered: QuickRailItem? { didSet { if hovered != oldValue { updateHover() } } }
    private let cardsHover = CALayer()
    private let buttonsHover = CALayer()
    /// Above each capsule's glass, which would cover layers added to the capsule itself.
    private let cardsHost = FlippedLayerView()
    private let buttonsHost = FlippedLayerView()
    private var press: (item: QuickRailItem?, start: CGPoint, moved: Bool)?
    private var tooltipTags: [NSView.ToolTipTag] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(cardsCapsule)
        addSubview(buttonsCapsule)
        cardsCapsule.addSubview(cardsHost)
        buttonsCapsule.addSubview(buttonsHost)
        for hover in [cardsHover, buttonsHover] {
            hover.cornerRadius = 10
            hover.cornerCurve = .continuous
            hover.isHidden = true
        }
        cardsHost.layer?.addSublayer(cardsHover)
        buttonsHost.layer?.addSublayer(buttonsHover)
        moreLabel.alignment = .center
        cardsCapsule.addSubview(moreLabel)
        for (_, _, label) in buttonIcons {
            let view = NSImageView()
            view.imageScaling = .scaleProportionallyDown
            view.setAccessibilityLabel(label)
            buttonsCapsule.addSubview(view)
            buttonViews.append(view)
        }
        onColorsChange = { [weak self] in self?.applyColors() }
        applyColors()
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static func slots(for count: Int) -> Int {
        max(min(count, maxCards) + (count > maxCards ? 1 : 0), 1)
    }

    /// The height the rail needs for `count` cards.
    static func height(cards count: Int) -> CGFloat {
        let cards = CGFloat(slots(for: count)) * cardPitch + 2 * capsulePadding
        let buttons = CGFloat(2) * buttonPitch + 2
        return margin + cards + capsuleGap + buttons + margin
    }

    func update(_ cards: [PluginCardSummary]) {
        self.cards = cards
        let shown = Array(cards.prefix(Self.maxCards))
        while cardIcons.count < shown.count {
            let icon = NSImageView()
            icon.imageScaling = .scaleProportionallyDown
            cardsCapsule.addSubview(icon)
            cardIcons.append(icon)
            let badge = NSView(frame: CGRect(x: 0, y: 0, width: 9, height: 9))
            badge.wantsLayer = true
            badge.layer?.cornerRadius = 4.5
            badge.layer?.borderWidth = 1.5
            cardsCapsule.addSubview(badge)
            badges.append(badge)
        }
        while cardIcons.count > shown.count {
            cardIcons.removeLast().removeFromSuperview()
            badges.removeLast().removeFromSuperview()
        }
        moreLabel.stringValue = cards.count > Self.maxCards ? "+\(cards.count - Self.maxCards)" : ""
        moreLabel.isHidden = cards.count <= Self.maxCards
        applyColors()
        needsLayout = true
    }

    private var shownCards: [PluginCardSummary] { Array(cards.prefix(Self.maxCards)) }

    private func applyColors() {
        for (index, view) in buttonViews.enumerated() {
            view.image = buttonIcons[index].1.image(size: 16, theme: theme, tint: theme.fg)
        }
        cardsHover.backgroundColor = theme.hover.cgColor
        buttonsHover.backgroundColor = theme.hover.cgColor
        moreLabel.textColor = theme.fgMuted
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for (index, card) in shownCards.enumerated() where index < cardIcons.count {
            cardIcons[index].image = card.image(size: Self.iconSide, theme: theme)
            cardIcons[index].alphaValue = card.isOffline ? 0.4 : 1
            badges[index].isHidden = card.status == .idle
            guard let badge = badges[index].layer else { continue }
            badge.backgroundColor = QuickRailStyle.color(card.status, theme: theme).cgColor
            badge.borderColor = theme.floating.withAlphaComponent(1).cgColor
            if card.status == .working, !reduceMotion {
                if badge.animation(forKey: "pulse") == nil {
                    let pulse = CABasicAnimation(keyPath: "opacity")
                    pulse.fromValue = 1
                    pulse.toValue = 0.35
                    pulse.duration = 0.9
                    pulse.autoreverses = true
                    pulse.repeatCount = .infinity
                    pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    badge.add(pulse, forKey: "pulse")
                }
            } else {
                badge.removeAnimation(forKey: "pulse")
            }
        }
    }

    override func layout() {
        super.layout()
        let x = ((bounds.width - Self.width) / 2).rounded()
        let slots = Self.slots(for: cards.count)
        cardsCapsule.frame = CGRect(x: x, y: Self.margin, width: Self.width, height: CGFloat(slots) * Self.cardPitch + 2 * Self.capsulePadding)
        let buttonsHeight = CGFloat(buttonIcons.count) * Self.buttonPitch + 2
        buttonsCapsule.frame = CGRect(x: x, y: cardsCapsule.frame.maxY + Self.capsuleGap, width: Self.width, height: buttonsHeight)
        cardsHost.frame = cardsCapsule.bounds
        buttonsHost.frame = buttonsCapsule.bounds

        var items: [(QuickRailItem, CGRect, String)] = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, card) in shownCards.enumerated() where index < cardIcons.count {
            let slot = CGRect(x: 0, y: Self.capsulePadding + CGFloat(index) * Self.cardPitch, width: Self.width, height: Self.cardPitch)
            let icon = CGRect(x: slot.midX - Self.iconSide / 2, y: slot.midY - Self.iconSide / 2, width: Self.iconSide, height: Self.iconSide)
            cardIcons[index].frame = icon
            badges[index].frame = CGRect(x: icon.maxX - 6, y: icon.maxY - 6, width: 9, height: 9)
            items.append((.card(card.target), slot.offsetBy(dx: cardsCapsule.frame.minX, dy: cardsCapsule.frame.minY),
                          "\(card.title)\n\(QuickRailStyle.subtitle(card))"))
        }
        if cards.count > Self.maxCards {
            let slot = CGRect(x: 0, y: Self.capsulePadding + CGFloat(Self.maxCards) * Self.cardPitch, width: Self.width, height: Self.cardPitch)
            let height = moreLabel.intrinsicContentSize.height
            moreLabel.frame = CGRect(x: 0, y: slot.midY - height / 2, width: Self.width, height: height)
            items.append((.more, slot.offsetBy(dx: cardsCapsule.frame.minX, dy: cardsCapsule.frame.minY), "\(cards.count - Self.maxCards) more tabs"))
        } else if cards.isEmpty {
            let slot = CGRect(x: 0, y: Self.capsulePadding, width: Self.width, height: Self.cardPitch)
            items.append((.list, slot.offsetBy(dx: cardsCapsule.frame.minX, dy: cardsCapsule.frame.minY), "No tabs open"))
        }
        for (index, view) in buttonViews.enumerated() {
            let frame = CGRect(x: (Self.width - 26) / 2, y: 1 + CGFloat(index) * Self.buttonPitch + (Self.buttonPitch - 26) / 2, width: 26, height: 26)
            view.frame = frame.insetBy(dx: 5, dy: 5)
            items.append((buttonIcons[index].0, frame.offsetBy(dx: buttonsCapsule.frame.minX, dy: buttonsCapsule.frame.minY),
                          buttonIcons[index].2))
        }
        CATransaction.commit()
        self.items = items.map { (item: $0.0, frame: $0.1, tooltip: $0.2) }
        tooltipTags.forEach(removeToolTip)
        tooltipTags = items.map { addToolTip($0.1, owner: $0.2 as NSString, userData: nil) }
        updateHover()
    }

    private func updateHover() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardsHover.isHidden = true
        buttonsHover.isHidden = true
        if let hovered, let frame = items.first(where: { $0.item == hovered })?.frame {
            if buttonsCapsule.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                buttonsHover.isHidden = false
                buttonsHover.frame = frame.offsetBy(dx: -buttonsCapsule.frame.minX, dy: -buttonsCapsule.frame.minY)
            } else {
                cardsHover.isHidden = false
                let local = frame.offsetBy(dx: -cardsCapsule.frame.minX, dy: -cardsCapsule.frame.minY)
                cardsHover.frame = CGRect(x: local.midX - 13, y: local.midY - 13, width: 26, height: 26)
            }
        }
        CATransaction.commit()
    }

    // MARK: Mouse

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return cardsCapsule.frame.contains(local) || buttonsCapsule.frame.contains(local) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func item(at point: CGPoint) -> QuickRailItem? {
        items.first { $0.frame.contains(point) }?.item
    }

    override func mouseMoved(with event: NSEvent) {
        hovered = item(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
    }

    override func mouseDown(with event: NSEvent) {
        press = (item(at: convert(event.locationInWindow, from: nil)), NSEvent.mouseLocation, false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard var press else { return }
        let location = NSEvent.mouseLocation
        if !press.moved, abs(location.y - press.start.y) > 4 { press.moved = true }
        self.press = press
        guard press.moved, let window else { return }
        onMove?(window.frame.midY + location.y - press.start.y)
        self.press?.start = location
    }

    override func mouseUp(with event: NSEvent) {
        defer { press = nil }
        guard let press else { return }
        if press.moved {
            onMoveEnded?()
        } else if let item = press.item, item == self.item(at: convert(event.locationInWindow, from: nil)) {
            onActivate?(item)
        }
    }
}

/// A flipped, layer-backed view that holds plain layers.
private final class FlippedLayerView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
