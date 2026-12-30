import TabCommon
import TabMobileKit
import UIKit

/// One quiet line of the agent's work: an icon, what happened, and a chevron when it opens.
/// Steps, groups of steps and thoughts all read this way, so the messages stand out.
final class StepLineView: UIView {
    enum Status { case none, running, failed, stopped }

    /// How far a step's details, and steps inside a group, sit from the line's edge: under its words.
    static let indent: CGFloat = 26

    let label = UILabel()
    private let icon = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let status = UIImageView()
    private let chevron = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        icon.tintColor = .tertiaryLabel
        icon.contentMode = .center
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.hidesWhenStopped = true
        spinner.transform = CGAffineTransform(scaleX: 0.7, y: 0.7)
        status.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        chevron.tintColor = .tertiaryLabel
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption2, scale: .small)
        for view in [icon, spinner, status, chevron] as [UIView] {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let row = UIStackView(arrangedSubviews: [icon, label, spinner, status, chevron, UIView()])
        row.spacing = 6
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            icon.widthAnchor.constraint(equalToConstant: Self.indent - 6),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// `expanded` is nil for a line that doesn't open.
    func show(icon symbol: AppIcon, status state: Status = .none, expanded: Bool?) {
        icon.image = symbol.systemImage
        if state == .running { spinner.startAnimating() } else { spinner.stopAnimating() }
        // Success is the usual case and goes unmarked; only what needs a look is flagged.
        status.isHidden = state != .failed && state != .stopped
        status.image = state == .failed ? AppIcon.circleAlert.systemImage : AppIcon.minusCircle.systemImage
        status.tintColor = state == .failed ? .systemRed : .tertiaryLabel
        chevron.isHidden = expanded == nil
        chevron.image = UIImage(systemName: expanded == true ? "chevron.up" : "chevron.down")
    }
}

/// Several steps as one line, "Edited 2 files, ran 3 commands", which opens to show them.
final class StepGroupCell: UICollectionViewCell {
    private let line = StepLineView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        line.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(line)
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            line.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            line.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: column.trailingAnchor),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ group: AgentStepGroup) {
        line.label.text = group.title
        line.show(icon: group.isThought ? .lightbulb : ToolCell.icon(group.category),
                  status: group.failures > 0 ? .failed : .none, expanded: group.expanded)
        accessibilityLabel = group.title
        accessibilityValue = [group.steps.count == 1 ? "1 step" : "\(group.steps.count) steps",
                              group.failures > 0 ? "\(group.failures) failed" : nil].compactMap { $0 }.joined(separator: ", ")
        accessibilityHint = group.expanded ? "Hides the steps" : "Shows the steps"
    }
}
