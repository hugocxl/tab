import UIKit

/// A full-window blur over a window while its scene isn't active, so the
/// snapshot iOS takes for the app switcher shows no terminal or agent text.
@MainActor
public enum PrivacyCurtain {
    static let tag = 0x7AB_C0DE

    /// Covers `window`, once.
    public static func cover(_ window: UIView) {
        guard curtain(in: window) == nil else { return }
        let curtain = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
        // Over the blur, so large text doesn't show through it.
        curtain.contentView.backgroundColor = .systemBackground.withAlphaComponent(0.6)
        curtain.tag = tag
        curtain.frame = window.bounds
        curtain.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        curtain.isAccessibilityElement = false
        curtain.accessibilityElementsHidden = true
        window.addSubview(curtain)
    }

    /// Takes the curtain off `window`.
    public static func uncover(_ window: UIView) {
        curtain(in: window)?.removeFromSuperview()
    }

    static func curtain(in window: UIView) -> UIView? {
        window.subviews.first { $0.tag == tag && $0 is UIVisualEffectView }
    }
}
