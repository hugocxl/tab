import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A phone tab's panes as a row of chips under the navigation bar: each
/// pane's icon, name and status, as its card lists it. With more panes than
/// fit named, only the chosen chip keeps its name and the rest show their
/// icon and status dot; the row scrolls when even those don't fit and keeps
/// the chosen one in view.
final class PaneSwitcherView: UIView {
    var onSelect: ((PaneId) -> Void)?
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private var chips: [PaneChip] = []
    /// Holds the chips to the row's width: firmly while they show names, so
    /// names truncate instead of pushing chips out of view; loosely once
    /// compact, so many chips scroll.
    private var fit = NSLayoutConstraint()
    private(set) var selected: PaneId?
    /// Panes shown with their names on every chip; more show icons.
    static let namedLimit = 3

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        scroll.addSubview(stack)
        // No wider than the row unless the chips need it.
        fit = stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor)
        fit.priority = .defaultLow - 1
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            // Chips fill the row while they fit, then scroll.
            stack.widthAnchor.constraint(greaterThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor),
            fit,
        ])
        stack.distribution = .fillEqually
        accessibilityLabel = "Panes"
        accessibilityContainerType = .semanticGroup
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows `panes`, `selected` chosen, reusing chips so a status change
    /// doesn't rebuild the row.
    func show(_ panes: [CardPane], selected: PaneId?) {
        while chips.count > panes.count { chips.removeLast().removeFromSuperview() }
        while chips.count < panes.count {
            let chip = PaneChip()
            chip.addAction(UIAction { [weak self, weak chip] _ in
                guard let self, let id = chip?.pane?.id else { return }
                onSelect?(id)
            }, for: .touchUpInside)
            chips.append(chip)
            stack.addArrangedSubview(chip)
        }
        // Equal named chips, as a segmented control's, while few; icons after.
        let compact = panes.count > Self.namedLimit
        stack.distribution = compact ? .equalSpacing : .fillEqually
        fit.priority = compact ? .defaultLow - 1 : .defaultHigh + 1
        for (index, (chip, pane)) in zip(chips, panes).enumerated() {
            chip.isCompact = compact
            chip.show(pane, selected: pane.id == selected, position: index + 1, of: panes.count)
        }
        let changed = self.selected != selected
        self.selected = selected
        if changed { revealSelected(animated: window != nil) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Once the chips have their sizes, such as on first showing.
        if bounds.width != laidOutWidth {
            laidOutWidth = bounds.width
            revealSelected(animated: false)
        }
    }

    private var laidOutWidth: CGFloat = 0

    private func revealSelected(animated: Bool) {
        guard let chip = chips.first(where: { $0.pane?.id == selected }) else { return }
        scroll.layoutIfNeeded()
        scroll.scrollRectToVisible(chip.frame.insetBy(dx: -24, dy: 0), animated: animated)
    }
}

/// One pane's chip: its icon, its name and its status mark.
private final class PaneChip: UIControl {
    private(set) var pane: CardPane?
    private let icon = UIImageView()
    private let label = UILabel()
    private let status = PaneStatusView(frame: .zero)
    private let row = UIStackView()
    private var iconSize: [NSLayoutConstraint] = []
    private var isChosen = false
    private var position = (index: 1, count: 1)
    /// Shows the name only while chosen, so many panes fit.
    var isCompact = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        icon.contentMode = .scaleAspectFit
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.lineBreakMode = .byTruncatingTail
        label.setContentHuggingPriority(.defaultHigh + 1, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultHigh - 1, for: .horizontal)
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 6
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        for view in [icon, label, status] { row.addArrangedSubview(view) }
        addSubview(row)
        // Long names truncate rather than push the other panes away.
        let maxWidth = widthAnchor.constraint(lessThanOrEqualToConstant: 220)
        // As narrow as the row allows, unless the stack shares the width out.
        let hug = row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
        hug.priority = .defaultLow
        maxWidth.priority = .required - 1
        NSLayoutConstraint.activate([
            // Centered, so an icon-only chip stays round at its 44pt minimum.
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 12),
            hug,
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 6),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            maxWidth,
        ])
        isAccessibilityElement = true
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.sizeIcons()
            guard let pane = self.pane else { return }
            self.drawIcon(pane)
            self.show(pane, selected: self.isChosen, position: self.position.index, of: self.position.count)
        }
        sizeIcons()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The icon's side at the reader's text size.
    private var side: CGFloat { UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 16, compatibleWith: traitCollection) }

    private func sizeIcons() {
        NSLayoutConstraint.deactivate(iconSize)
        iconSize = [icon.widthAnchor.constraint(equalToConstant: side), icon.heightAnchor.constraint(equalToConstant: side),
                    status.widthAnchor.constraint(equalToConstant: side), status.heightAnchor.constraint(equalToConstant: side)]
        NSLayoutConstraint.activate(iconSize)
        status.side = side
    }

    private func drawIcon(_ pane: CardPane) {
        icon.image = pane.icon.mark.image(side: side, artwork: pane.icon.artwork, hue: pane.hue)
    }

    func show(_ pane: CardPane, selected: Bool, position: Int, of count: Int) {
        if self.pane?.icon != pane.icon { drawIcon(pane) }
        self.pane = pane
        label.text = pane.title
        label.isHidden = isCompact && !selected
        status.status = pane.status
        status.isHidden = pane.status == .idle
        isChosen = selected
        self.position = (position, count)
        label.textColor = selected ? .label : TabTheme.fgMuted
        label.font = .preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
            .withTraits(selected ? .traitBold : [])
        backgroundColor = selected ? TabTheme.accentSoft : .clear
        accessibilityLabel = pane.title
        accessibilityValue = [pane.status.spokenName, "\(position) of \(count)"].compactMap { $0 }.joined(separator: ", ")
        accessibilityTraits = selected ? [.button, .selected] : .button
        accessibilityHint = selected ? nil : "Shows this pane."
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }
}
