import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// The tab bar's bottom accessory: the agent that most needs you, with what it
/// waits for, opened with one tap. Inline beside a minimized tab bar it keeps
/// to one line.
final class AgentAccessoryView: UIControl {
    private let icon = UIImageView()
    private let status = PaneStatusView(frame: .zero)
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let labels = UIStackView()
    private(set) var agent: UrgentAgent?

    override init(frame: CGRect) {
        super.init(frame: frame)
        icon.contentMode = .scaleAspectFit
        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .label
        detailLabel.font = .preferredFont(forTextStyle: .caption1)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.textColor = .secondaryLabel
        labels.axis = .vertical
        labels.addArrangedSubview(titleLabel)
        labels.addArrangedSubview(detailLabel)
        labels.isUserInteractionEnabled = false
        let row = UIStackView(arrangedSubviews: [icon, labels, status])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        let side = UIFontMetrics(forTextStyle: .body).scaledValue(for: 22)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 4),
            icon.widthAnchor.constraint(equalToConstant: side),
            icon.heightAnchor.constraint(equalToConstant: side),
            status.widthAnchor.constraint(equalToConstant: CardStyle.iconSide),
            status.heightAnchor.constraint(equalToConstant: CardStyle.iconSide),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        registerForTraitChanges([UITraitTabAccessoryEnvironment.self]) { (self: Self, _: UITraitCollection) in
            self.detailLabel.isHidden = self.traitCollection.tabAccessoryEnvironment == .inline
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ agent: UrgentAgent) {
        self.agent = agent
        let side = UIFontMetrics(forTextStyle: .body).scaledValue(for: 22)
        icon.image = agent.pane.icon.mark.image(side: side, artwork: agent.pane.icon.artwork, hue: agent.pane.hue)
        titleLabel.text = agent.card.title
        detailLabel.text = "\(agent.pane.title) · \(agent.summary)"
        status.status = agent.pane.status
        accessibilityLabel = "\(agent.pane.title), \(agent.summary): \(agent.card.title)"
        accessibilityHint = "Opens its tab"
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }
}
