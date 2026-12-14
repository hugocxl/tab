import UIKit

/// The first screen: what Tab on a phone is, and pairing with a Mac. It
/// scrolls once the text grows past the screen, and the icon gives way to
/// the text at the largest sizes.
final class WelcomeViewController: UIViewController {
    var onScan: (() -> Void)?
    var onPaste: (() -> Void)?

    private weak var icon: UIImageView?
    private var iconSide: NSLayoutConstraint?
    private var badges: [(UILabel, NSLayoutConstraint, NSLayoutConstraint)] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let icon = UIImageView(image: UIImage(named: "Mascot"))
        icon.contentMode = .scaleAspectFill
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        icon.accessibilityIgnoresInvertColors = true
        let iconShadow = UIView()
        iconShadow.layer.shadowColor = UIColor.black.cgColor
        iconShadow.layer.shadowOpacity = 0.18
        iconShadow.layer.shadowRadius = 18
        iconShadow.layer.shadowOffset = CGSize(width: 0, height: 8)
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconShadow.addSubview(icon)

        let title = UILabel()
        title.text = "Tab"
        title.font = UIFont.preferredFont(forTextStyle: .largeTitle).withTraits(.traitBold)
        title.adjustsFontForContentSizeCategory = true
        title.accessibilityTraits = .header
        let subtitle = UILabel()
        subtitle.text = "Your Mac's terminals and agents, wherever you are."
        subtitle.font = .preferredFont(forTextStyle: .title3)
        subtitle.adjustsFontForContentSizeCategory = true
        subtitle.textColor = .secondaryLabel
        subtitle.numberOfLines = 0
        subtitle.textAlignment = .center

        let steps = UIStackView(arrangedSubviews: [
            step("1", "On your Mac, open Tab, then Settings → Mobile."),
            step("2", "Turn on Allow mobile devices."),
            step("3", "Choose Show Pairing Code and scan it."),
        ])
        steps.axis = .vertical
        steps.spacing = 14
        let card = UIView()
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 22
        card.layer.cornerCurve = .continuous
        steps.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(steps)

        var scanConfiguration = UIButton.Configuration.prominentGlass()
        scanConfiguration.title = "Scan Pairing Code"
        scanConfiguration.image = UIImage(systemName: "qrcode.viewfinder")
        scanConfiguration.imagePadding = 8
        scanConfiguration.buttonSize = .large
        scanConfiguration.titleLineBreakMode = .byWordWrapping
        let scan = UIButton(configuration: scanConfiguration, primaryAction: UIAction { [weak self] _ in self?.onScan?() })
        var pasteConfiguration = UIButton.Configuration.glass()
        pasteConfiguration.title = "Paste Link"
        pasteConfiguration.buttonSize = .large
        pasteConfiguration.titleLineBreakMode = .byWordWrapping
        let paste = UIButton(configuration: pasteConfiguration, primaryAction: UIAction { [weak self] _ in self?.onPaste?() })

        let header = UIStackView(arrangedSubviews: [iconShadow, title, subtitle])
        header.axis = .vertical
        header.alignment = .center
        header.spacing = 12
        header.setCustomSpacing(24, after: iconShadow)
        let buttons = UIStackView(arrangedSubviews: [scan, paste])
        buttons.axis = .vertical
        buttons.spacing = 12
        let content = UIStackView(arrangedSubviews: [header, card, buttons])
        content.axis = .vertical
        content.spacing = 32
        content.translatesAutoresizingMaskIntoConstraints = false

        let scroll = UIScrollView()
        scroll.alwaysBounceVertical = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(content)

        let side = icon.widthAnchor.constraint(equalToConstant: 112)
        iconSide = side
        let readable = scroll.frameLayoutGuide
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            side,
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            icon.topAnchor.constraint(equalTo: iconShadow.topAnchor),
            icon.bottomAnchor.constraint(equalTo: iconShadow.bottomAnchor),
            icon.leadingAnchor.constraint(equalTo: iconShadow.leadingAnchor),
            icon.trailingAnchor.constraint(equalTo: iconShadow.trailingAnchor),
            steps.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            steps.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
            steps.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            steps.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),

            // Centered while it fits; from the top, scrolling, once it doesn't.
            content.topAnchor.constraint(greaterThanOrEqualTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            content.bottomAnchor.constraint(lessThanOrEqualTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
            content.centerYAnchor.constraint(equalTo: scroll.contentLayoutGuide.centerYAnchor),
            scroll.contentLayoutGuide.heightAnchor.constraint(greaterThanOrEqualTo: scroll.safeAreaLayoutGuide.heightAnchor),
            scroll.contentLayoutGuide.widthAnchor.constraint(equalTo: readable.widthAnchor),
            content.centerXAnchor.constraint(equalTo: scroll.contentLayoutGuide.centerXAnchor),
            content.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: view.layoutMarginsGuide.leadingAnchor, constant: 8),
            content.trailingAnchor.constraint(lessThanOrEqualTo: view.layoutMarginsGuide.trailingAnchor, constant: -8),
        ])
        let preferredWidth = content.widthAnchor.constraint(equalToConstant: 440)
        preferredWidth.priority = .defaultHigh
        preferredWidth.isActive = true
        // Hugs the content when it is taller than the screen, so it starts at the top.
        let hug = scroll.contentLayoutGuide.heightAnchor.constraint(equalTo: content.heightAnchor, constant: 32)
        hug.priority = .defaultLow
        hug.isActive = true

        self.icon = icon
        updateSizes()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitVerticalSizeClass.self]) { (self: Self, _) in
            self.updateSizes()
        }
    }

    /// The icon shrinks for the largest text and short screens; the step
    /// numbers grow with the text beside them.
    private func updateSizes() {
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let short = traitCollection.verticalSizeClass == .compact
        let side: CGFloat = large || short ? 72 : 112
        iconSide?.constant = side
        icon?.layer.cornerRadius = side * 0.25
        let badge = UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 26, compatibleWith: traitCollection)
        for (label, width, height) in badges {
            width.constant = badge
            height.constant = badge
            label.layer.cornerRadius = badge / 2
        }
    }

    private func step(_ number: String, _ text: String) -> UIView {
        let badge = UILabel()
        badge.text = number
        badge.font = .preferredFont(forTextStyle: .subheadline).withTraits(.traitBold)
        badge.adjustsFontForContentSizeCategory = true
        badge.textAlignment = .center
        badge.textColor = .white
        badge.backgroundColor = .tintColor
        badge.layer.masksToBounds = true
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.isAccessibilityElement = false
        let width = badge.widthAnchor.constraint(equalToConstant: 26)
        let height = badge.heightAnchor.constraint(equalToConstant: 26)
        NSLayoutConstraint.activate([width, height])
        badges.append((badge, width, height))
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.accessibilityLabel = "Step \(number). \(text)"
        let row = UIStackView(arrangedSubviews: [badge, label])
        row.spacing = 12
        row.alignment = .center
        return row
    }
}
