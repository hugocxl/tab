import AppKit
import QuartzCore
import TabApp
import TabCore

/// What a spot on the rail stands for.
enum QuickRailItem: Equatable {
    case card(SidebarListing.Target)
    case more
    case capture
}

/// The rail on one screen's edge: a glass capsule with an icon per sidebar
/// card (its lead pane's glyph, with a dot when it is busy or waiting), and
/// a small capsule below it to send a screenshot to an agent. Resting the
/// pointer on the cards opens the quick sidebar; dragging either capsule
/// moves the rail along the edge.
final class QuickRailView: ThemedView {
    static let width: CGFloat = 38
    static let margin: CGFloat = 6
    private static let cardPitch: CGFloat = 30
    private static let buttonPitch: CGFloat = 32
    private static let capsulePadding: CGFloat = 5
    private static let capsuleGap: CGFloat = 8
    private static let iconSide: CGFloat = 18
    static let maxCards = 12

    /// The pointer rests on the cards capsule, on `item`.
    var onHover: ((QuickRailItem) -> Void)?
    var onActivate: ((QuickRailItem) -> Void)?
    /// The rail was dragged to a new center, in screen coordinates.
    var onMove: ((CGFloat) -> Void)?

    private let cardsCapsule = QuickRailSurface(style: .screenEdgeCapsule)
    private let buttonsCapsule = QuickRailSurface(style: .screenEdgeCapsule)
    private var cards: [PluginCardSummary] = []
    private var cardIcons: [NSImageView] = []
    private var badges: [NSView] = []
    private let moreLabel = makeLabel("", font: .systemFont(ofSize: 10, weight: .semibold))
    private var items: [(item: QuickRailItem, frame: CGRect)] = []
    private let captureIcon = NSImageView()
    private var hovered: QuickRailItem? { didSet { if hovered != oldValue { updateHover() } } }
    private let cardsHover = CALayer()
    private let buttonsHover = CALayer()
    /// Above each capsule's glass, which would cover layers added to the capsule itself.
    private let cardsHost = FlippedLayerView()
    private let buttonsHost = FlippedLayerView()
    private var press: (item: QuickRailItem?, start: CGPoint, moved: Bool)?
    private var restWork: DispatchWorkItem?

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
        captureIcon.imageScaling = .scaleProportionallyDown
        captureIcon.setAccessibilityLabel("Screenshot to an Agent")
        captureIcon.toolTip = "Screenshot to an Agent"
        buttonsCapsule.addSubview(captureIcon)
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
        return margin + cards + capsuleGap + buttonPitch + 2 + margin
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
        captureIcon.image = AppIcon.image.image(size: 16, theme: theme, tint: theme.fg)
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
            badge.borderColor = theme.bg.withAlphaComponent(1).cgColor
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
        buttonsCapsule.frame = CGRect(x: x, y: cardsCapsule.frame.maxY + Self.capsuleGap, width: Self.width, height: Self.buttonPitch + 2)
        cardsHost.frame = cardsCapsule.bounds
        buttonsHost.frame = buttonsCapsule.bounds

        var items: [(QuickRailItem, CGRect)] = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, card) in shownCards.enumerated() where index < cardIcons.count {
            let slot = CGRect(x: 0, y: Self.capsulePadding + CGFloat(index) * Self.cardPitch, width: Self.width, height: Self.cardPitch)
            let icon = CGRect(x: slot.midX - Self.iconSide / 2, y: slot.midY - Self.iconSide / 2, width: Self.iconSide, height: Self.iconSide)
            cardIcons[index].frame = icon
            badges[index].frame = CGRect(x: icon.maxX - 6, y: icon.maxY - 6, width: 9, height: 9)
            items.append((.card(card.target), slot.offsetBy(dx: cardsCapsule.frame.minX, dy: cardsCapsule.frame.minY)))
        }
        if cards.count > Self.maxCards || cards.isEmpty {
            let index = cards.isEmpty ? 0 : Self.maxCards
            let slot = CGRect(x: 0, y: Self.capsulePadding + CGFloat(index) * Self.cardPitch, width: Self.width, height: Self.cardPitch)
            let height = moreLabel.intrinsicContentSize.height
            moreLabel.frame = CGRect(x: 0, y: slot.midY - height / 2, width: Self.width, height: height)
            items.append((.more, slot.offsetBy(dx: cardsCapsule.frame.minX, dy: cardsCapsule.frame.minY)))
        }
        let button = CGRect(x: (Self.width - 26) / 2, y: 1 + (Self.buttonPitch - 26) / 2, width: 26, height: 26)
        captureIcon.frame = button.insetBy(dx: 5, dy: 5)
        items.append((.capture, button.offsetBy(dx: buttonsCapsule.frame.minX, dy: buttonsCapsule.frame.minY)))
        CATransaction.commit()
        self.items = items.map { (item: $0.0, frame: $0.1) }
        updateHover()
    }

    private func updateHover() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardsHover.isHidden = true
        buttonsHover.isHidden = true
        if let hovered, let frame = items.first(where: { $0.item == hovered })?.frame {
            let inButtons = buttonsCapsule.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
            let capsule = inButtons ? buttonsCapsule : cardsCapsule
            let layer = inButtons ? buttonsHover : cardsHover
            let local = frame.offsetBy(dx: -capsule.frame.minX, dy: -capsule.frame.minY)
            layer.isHidden = false
            layer.frame = CGRect(x: local.midX - 13, y: local.midY - 13, width: 26, height: 26)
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
        let point = convert(event.locationInWindow, from: nil)
        hovered = item(at: point)
        scheduleRest(at: point)
    }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
        restWork?.cancel()
        restWork = nil
    }

    /// Passing the pointer over the rail opens nothing; resting on its cards
    /// for a moment opens the quick sidebar.
    private func scheduleRest(at point: CGPoint) {
        restWork?.cancel()
        restWork = nil
        guard press == nil, cardsCapsule.frame.contains(point), let item = item(at: point) ?? (cards.isEmpty ? .more : nil) else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.press == nil else { return }
                self.restWork = nil
                self.onHover?(self.hovered ?? item)
            }
        }
        restWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    override func mouseDown(with event: NSEvent) {
        restWork?.cancel()
        restWork = nil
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
        guard let press, !press.moved else { return }
        if let item = press.item, item == self.item(at: convert(event.locationInWindow, from: nil)) {
            onActivate?(item)
        }
    }
}

/// A flipped, layer-backed view that holds plain layers.
final class FlippedLayerView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
