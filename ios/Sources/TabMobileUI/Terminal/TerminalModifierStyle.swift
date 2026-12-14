import UIKit

/// How a latched or locked modifier key looks, the same on the accessory bar
/// and the full keyboard: tinted glass with a bold title while it applies to
/// the next key, plus a small lock once it stays on until tapped again.
@MainActor
enum TerminalModifierStyle {
    /// `base` is the key's look while off.
    static func configuration(_ base: UIButton.Configuration, active: Bool, locked: Bool) -> UIButton.Configuration {
        guard active else { return base }
        var configuration = UIButton.Configuration.prominentGlass()
        configuration.cornerStyle = base.cornerStyle
        configuration.contentInsets = base.contentInsets
        configuration.titleLineBreakMode = base.titleLineBreakMode
        configuration.baseForegroundColor = .white
        if var title = base.attributedTitle {
            let size = title.font?.pointSize ?? UIFont.preferredFont(forTextStyle: .subheadline).pointSize
            title.font = UIFont.systemFont(ofSize: size, weight: .bold)
            configuration.attributedTitle = title
        }
        if locked {
            configuration.image = UIImage(systemName: "lock.fill",
                                          withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .bold))
            configuration.imagePlacement = .trailing
            configuration.imagePadding = 3
        }
        return configuration
    }

    /// What VoiceOver says after the key's name.
    static func accessibilityValue(active: Bool, locked: Bool) -> String? {
        locked ? "Locked" : active ? "On" : nil
    }

    /// Shows `button` in the modifier's state; `base` is its look while off.
    static func apply(to button: UIButton, base: UIButton.Configuration, active: Bool, locked: Bool) {
        button.configuration = configuration(base, active: active, locked: locked)
        button.isSelected = active
        button.accessibilityValue = accessibilityValue(active: active, locked: locked)
    }
}

/// Fonts for the on-screen keys: they follow Dynamic Type up to a size that
/// still fits a key.
@MainActor
enum TerminalKeyFont {
    static func monospaced(_ size: CGFloat, weight: UIFont.Weight = .medium) -> UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: size, weight: weight),
                                                      maximumPointSize: size * 1.35)
    }

    static func label(_ size: CGFloat, weight: UIFont.Weight = .medium) -> UIFont {
        UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: size, weight: weight),
                                                             maximumPointSize: size * 1.35)
    }

    static func symbol(_ size: CGFloat = 15) -> UIImage.SymbolConfiguration {
        UIImage.SymbolConfiguration(pointSize: UIFontMetrics(forTextStyle: .body).scaledValue(for: size).clamped(to: size...size * 1.35),
                                    weight: .semibold)
    }
}

private extension CGFloat {
    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
}
