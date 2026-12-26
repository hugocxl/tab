import AppKit

/// Shows an agent at work over the page: its pointer where it acts, and a
/// badge. It is a view beside the web view, so pages, snapshots and `tab
/// browser` screenshots never see it, and it takes no clicks.
final class BrowserAgentPresence: ThemedView {
    static let badgeTime: TimeInterval = 5
    static let pointerTime: TimeInterval = 3

    private let pointer = NSImageView()
    private let badge = ThemedBackground(color: { $0.accent })
    private let label = makeLabel("Agent", font: AppFont.footnote)
    private var hideBadge: DispatchWorkItem?
    private var hidePointer: DispatchWorkItem?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        pointer.isHidden = true
        pointer.imageScaling = .scaleProportionallyUpOrDown
        pointer.frame.size = NSSize(width: 20, height: 20)
        pointer.wantsLayer = true
        pointer.shadow = {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 3
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.4)
            return shadow
        }()
        badge.isHidden = true
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.cornerRadius = 10
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(label)
        addSubview(badge)
        addSubview(pointer)
        NSLayoutConstraint.activate([
            badge.heightAnchor.constraint(equalToConstant: 20),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            badge.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            label.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: -9),
            label.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
        ])
        themeDidChange()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func themeDidChange() {
        pointer.image = Self.arrow(theme.accent)
    }

    var showsBadge: Bool { !badge.isHidden }
    var pointerPosition: NSPoint? { pointer.isHidden ? nil : pointer.frame.origin }

    /// An agent used the pane just now.
    func agentUsed() {
        badge.isHidden = false
        hideBadge?.cancel()
        hideBadge = later(Self.badgeTime) { [weak self] in self?.badge.isHidden = true }
    }

    /// Moves the pointer to where an agent acts, in window coordinates.
    func point(at place: NSPoint) {
        let target = convert(place, from: nil)
        guard bounds.contains(target) else { return }
        let wasHidden = pointer.isHidden
        pointer.isHidden = false
        if wasHidden || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            pointer.setFrameOrigin(target)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                pointer.animator().setFrameOrigin(target)
            }
        }
        hidePointer?.cancel()
        hidePointer = later(Self.pointerTime) { [weak self] in self?.pointer.isHidden = true }
    }

    private func later(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) -> DispatchWorkItem {
        let work = DispatchWorkItem { MainActor.assumeIsolated(body) }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return work
    }

    /// A pointer whose tip is the image's top left corner.
    private static func arrow(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 20, height: 20), flipped: true) { _ in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 1, y: 1))
            path.line(to: NSPoint(x: 6, y: 17))
            path.line(to: NSPoint(x: 9, y: 9.5))
            path.line(to: NSPoint(x: 16.5, y: 6.5))
            path.close()
            path.lineJoinStyle = .round
            path.lineWidth = 1.5
            color.setFill()
            path.fill()
            NSColor.white.setStroke()
            path.stroke()
            return true
        }
    }
}
