import AppKit
import TabApp

/// A borderless panel that floats over every app, on every Space and over
/// full-screen apps, without activating Tab. Only panels made `keyable` take
/// the keyboard, and then still without activating Tab, so the app you were
/// in stays frontmost.
final class QuickRailPanel: NSPanel {
    private let keyable: Bool

    init(frame: CGRect, keyable: Bool, resizable: Bool = false) {
        self.keyable = keyable
        var style: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        if resizable { style.insert(.resizable) }
        super.init(contentRect: frame, styleMask: style, backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        canHide = false
        isMovable = false
        animationBehavior = .utilityWindow
        becomesKeyOnlyIfNeeded = false
    }

    override var canBecomeKey: Bool { keyable }
    override var canBecomeMain: Bool { false }
}

/// The surface of a floating card: glass under the theme's floating fill,
/// with a hairline border.
class QuickRailSurface: ThemedView {
    let glass: GlassView
    private let radius: CGFloat

    init(style: GlassView.Style) {
        glass = GlassView(style: style)
        radius = style.cornerRadius
        super.init(frame: .zero)
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        addSubview(glass)
        onColorsChange = { [weak self] in self?.applySurfaceColors() }
        applySurfaceColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func applySurfaceColors() {
        appearance = theme.nsAppearance
        glass.appearance = theme.nsAppearance
        // Over any app's content, the card needs more body than in Tab's window.
        layer?.backgroundColor = theme.floating.withAlphaComponent(theme.glassEnabled ? 0.72 : 0.97).cgColor
        layer?.borderColor = theme.border.cgColor
        colorsDidChange()
    }

    /// Subclasses recolor their own views here.
    func colorsDidChange() {}

    override func layout() {
        super.layout()
        glass.frame = bounds
    }
}

/// Status colors and labels shared by the rail and the list.
enum QuickRailStyle {
    @MainActor
    static func color(_ status: PluginActivityStatus, theme: AppTheme) -> NSColor {
        switch status {
        case .working: return theme.info
        case .blocked: return theme.warning
        case .done: return theme.success
        case .error: return theme.danger
        case .paused, .running: return theme.fgMuted
        case .idle: return theme.fgDim
        }
    }

    static func label(_ status: PluginActivityStatus) -> String {
        switch status {
        case .working: return "Working"
        case .blocked: return "Waiting for you"
        case .done: return "Finished"
        case .error: return "Stopped with an error"
        case .paused: return "Paused"
        case .running: return "Running"
        case .idle: return "Idle"
        }
    }

    static func elapsed(since: Date?, now: Date = Date()) -> String? {
        guard let since else { return nil }
        let seconds = max(Int(now.timeIntervalSince(since)), 0)
        return seconds < 60 ? "now" : seconds < 3600 ? "\(seconds / 60)m" : "\(seconds / 3600)h"
    }

    /// "Waiting for you · 4m · running tests" for a busy pane, else its own detail.
    static func subtitle(_ pane: PluginPaneSummary, now: Date = Date()) -> String {
        var parts: [String] = []
        if pane.status != .idle {
            parts.append(label(pane.status))
            if let elapsed = elapsed(since: pane.since, now: now) { parts.append(elapsed) }
        }
        if let detail = pane.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty { parts.append(detail) }
        return parts.isEmpty ? label(.idle) : parts.joined(separator: " · ")
    }

    /// A card's second line: its branch, what its most pressing pane is
    /// doing and how many panes it has.
    static func subtitle(_ card: PluginCardSummary, now: Date = Date()) -> String {
        var parts: [String] = []
        if let branch = card.branch { parts.append(branch) }
        if card.panes.count == 1, let pane = card.panes.first {
            parts.append(subtitle(pane, now: now))
        } else {
            if card.status != .idle { parts.append(label(card.status)) }
            if card.panes.count > 1 { parts.append("\(card.panes.count) panes") }
        }
        if card.isOffline { parts.append("Offline") }
        return parts.isEmpty ? (card.panes.isEmpty ? "Project" : label(.idle)) : parts.joined(separator: " · ")
    }

    /// Cards under their sidebar sections, in the sidebar's order.
    static func groups(_ cards: [PluginCardSummary]) -> [(name: String, cards: [PluginCardSummary])] {
        var groups: [(name: String, cards: [PluginCardSummary])] = []
        for card in cards {
            if let index = groups.firstIndex(where: { $0.name == card.group }) {
                groups[index].cards.append(card)
            } else {
                groups.append((card.group, [card]))
            }
        }
        return groups
    }

    /// The native agent a card stands for when it holds nothing else, which
    /// opens in the floating chat instead of in Tab.
    static func soleAgent(_ card: PluginCardSummary) -> PluginPaneSummary? {
        guard card.panes.count == 1, let pane = card.panes.first, pane.isNativeAgent else { return nil }
        return pane
    }
}
