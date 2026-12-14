import TabMobileKit
import TabProtocol
import UIKit

/// The keys a phone keyboard lacks, floating above it in Liquid Glass:
/// Escape, Control-C, latching Control and Option, Tab, the symbols shells
/// use most and paste, with a key to drag the cursor around and one to hide
/// the keyboard always in reach.
final class TerminalAccessoryBar: UIInputView, TerminalKeysDisplay {
    private weak var terminal: TerminalView?
    private var modifierButtons: [(KeyModifiers, UIButton, UIButton.Configuration)] = []

    private static let height: CGFloat = 56
    private static let keyHeight: CGFloat = 44

    init(terminal: TerminalView) {
        self.terminal = terminal
        super.init(frame: CGRect(x: 0, y: 0, width: 390, height: Self.height), inputViewStyle: .default)
        allowsSelfSizing = true
        backgroundColor = .clear
        build()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: Self.height) }

    private func build() {
        // Separate capsules: keys, the cursor key and the rest never morph into each other.
        let scroll = FadingScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        addSubview(scroll)

        let keys = group([
            textButton("esc", accessibility: "Escape") { [weak self] in self?.terminal?.sendKey("escape") },
            textButton("^C", accessibility: "Control-C") { [weak self] in self?.terminal?.sendInterrupt() },
            modifierButton("ctrl", accessibility: "Control", modifier: .control),
            modifierButton("opt", accessibility: "Option", modifier: .alt),
            symbolButton("arrow.right.to.line", accessibility: "Tab") { [weak self] in self?.terminal?.sendKey("tab") },
        ])
        let paste = group([
            symbolButton("doc.on.clipboard", accessibility: "Paste") { [weak self] in self?.terminal?.paste() },
        ])
        let symbols = group(["~", "/", "|", "-", "_", "*", "$", "&", ";", ":", "`", "\"", "'", "<", ">",
                             "{", "}", "[", "]", "(", ")", "#", "!", "\\", "="].map { symbol in
            textButton(symbol, accessibility: symbol) { [weak self] in self?.terminal?.insertText(symbol) }
        })
        // Outside the scrolling keys, so a sideways drag moves the cursor, not the bar.
        let pad = TerminalCursorPad()
        pad.onArrow = { [weak self] arrow in self?.terminal?.sendKey(arrow.key) }
        let cursor = group([pad])
        let hide = group([
            symbolButton("keyboard.chevron.compact.down", accessibility: "Hide Keyboard") { [weak self] in
                self?.terminal?.resignFirstResponder()
            },
        ])

        let stack = UIStackView(arrangedSubviews: [keys, paste, symbols])
        stack.axis = .horizontal
        stack.spacing = 8
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        for view in [cursor, hide] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: cursor.leadingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),

            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -16),
            stack.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: Self.keyHeight),

            cursor.trailingAnchor.constraint(equalTo: hide.leadingAnchor, constant: -6),
            cursor.centerYAnchor.constraint(equalTo: centerYAnchor),
            hide.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -10),
            hide.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    /// Keys sharing one capsule of glass.
    private func group(_ keys: [UIView]) -> UIView {
        let glass = UIGlassEffect()
        glass.isInteractive = true
        let capsule = UIVisualEffectView(effect: glass)
        capsule.cornerConfiguration = .capsule()
        let stack = UIStackView(arrangedSubviews: keys)
        stack.axis = .horizontal
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        capsule.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: capsule.contentView.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: capsule.contentView.trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: capsule.contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: capsule.contentView.bottomAnchor),
            capsule.heightAnchor.constraint(equalToConstant: Self.keyHeight),
        ])
        return capsule
    }

    private func baseConfiguration() -> UIButton.Configuration {
        var configuration = UIButton.Configuration.plain()
        configuration.baseForegroundColor = .label
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 7, bottom: 6, trailing: 7)
        return configuration
    }

    private func textConfiguration(_ title: String) -> UIButton.Configuration {
        var configuration = baseConfiguration()
        var attributes = AttributeContainer()
        attributes.font = TerminalKeyFont.monospaced(16)
        configuration.attributedTitle = AttributedString(title, attributes: attributes)
        return configuration
    }

    private func textButton(_ title: String, accessibility: String, action: @escaping () -> Void) -> UIButton {
        button(textConfiguration(title), accessibility: accessibility, action: action)
    }

    private func modifierButton(_ title: String, accessibility: String, modifier: KeyModifiers) -> UIButton {
        let base = textConfiguration(title)
        let button = button(base, accessibility: accessibility) { [weak self] in self?.terminal?.tap(modifier) }
        modifierButtons.append((modifier, button, base))
        return button
    }

    private func symbolButton(_ symbol: String, accessibility: String, action: @escaping () -> Void) -> UIButton {
        var configuration = baseConfiguration()
        configuration.image = UIImage(systemName: symbol, withConfiguration: TerminalKeyFont.symbol())
        return button(configuration, accessibility: accessibility, action: action)
    }

    private func button(_ configuration: UIButton.Configuration, accessibility: String,
                        action: @escaping () -> Void) -> UIButton {
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in
            UIDevice.current.playInputClick()
            action()
        })
        button.accessibilityLabel = accessibility
        button.accessibilityTraits.insert(.keyboardKey)
        button.largeContentTitle = accessibility
        button.showsLargeContentViewer = true
        button.addInteraction(UILargeContentViewerInteraction())
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 38).isActive = true
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.keyHeight).isActive = true
        return button
    }

    // MARK: Modifiers

    func show(_ latch: TerminalKeyLatch) {
        for (modifier, button, base) in modifierButtons {
            TerminalModifierStyle.apply(to: button, base: base, active: latch.active.contains(modifier),
                                        locked: latch.locked.contains(modifier))
        }
    }
}

extension TerminalAccessoryBar: UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

/// A key to slide a finger over: each step sends an arrow key, as the space
/// bar moves the cursor on the system keyboard. VoiceOver adjusts it left and
/// right, and offers all four arrows as actions.
final class TerminalCursorPad: UIView {
    var onArrow: ((TerminalCursorDrag.Arrow) -> Void)?
    private var drag = TerminalCursorDrag()
    private let feedback = UISelectionFeedbackGenerator()
    private let icon = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        icon.image = UIImage(systemName: "arrow.up.and.down.and.arrow.left.and.right",
                             withConfiguration: TerminalKeyFont.symbol())
        icon.tintColor = .label
        icon.contentMode = .center
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthAnchor.constraint(equalToConstant: 64),
        ])
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)

        isAccessibilityElement = true
        accessibilityLabel = "Move Cursor"
        accessibilityHint = "Drag to send arrow keys."
        accessibilityTraits = [.adjustable, .keyboardKey]
        accessibilityCustomActions = TerminalCursorDrag.Arrow.allCases.map { arrow in
            UIAccessibilityCustomAction(name: Self.name(arrow)) { [weak self] _ in
                self?.onArrow?(arrow)
                return true
            }
        }
        largeContentTitle = "Move Cursor"
        largeContentImage = icon.image
        showsLargeContentViewer = true
        addInteraction(UILargeContentViewerInteraction())
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private static func name(_ arrow: TerminalCursorDrag.Arrow) -> String {
        switch arrow {
        case .left: "Left"
        case .right: "Right"
        case .up: "Up"
        case .down: "Down"
        }
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            if gesture.state == .began {
                feedback.prepare()
                UIView.animate(withDuration: 0.15) { self.icon.alpha = 0.4 }
            }
            let moved = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            let arrows = drag.move(dx: Double(moved.x), dy: Double(moved.y))
            guard !arrows.isEmpty else { return }
            feedback.selectionChanged()
            for arrow in arrows { onArrow?(arrow) }
        default:
            drag.end()
            UIView.animate(withDuration: 0.15) { self.icon.alpha = 1 }
        }
    }

    override func accessibilityIncrement() { onArrow?(.right) }
    override func accessibilityDecrement() { onArrow?(.left) }
}

/// A scroll view whose content fades out at the edges it can scroll toward.
final class FadingScrollView: UIScrollView {
    private let fade = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        layer.mask = fade
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        let width = max(bounds.width, 1)
        let edge = min(0.5, 24 / width)
        let canLeft = contentOffset.x > 1
        let canRight = contentOffset.x + bounds.width < contentSize.width - 1
        let clear = UIColor.clear.cgColor
        let solid = UIColor.black.cgColor
        fade.colors = [canLeft ? clear : solid, solid, solid, canRight ? clear : solid]
        fade.locations = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
        CATransaction.commit()
    }
}
