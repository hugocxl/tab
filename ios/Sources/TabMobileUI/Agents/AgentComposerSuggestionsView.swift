import TabCommon
import TabMobileKit
import UIKit

/// What `/` and `@` offer above the composer: commands and skills, files, and other
/// conversations. Tapping one completes the token the caret is in.
final class AgentComposerSuggestionsView: AgentPanelCard {
    var onChoose: ((AgentComposerSuggestion) -> Void)?
    private static let visibleRows = 5
    private let scroll = UIScrollView()
    private let rows = UIStackView()
    private let note = UILabel()
    private var shown: [AgentComposerSuggestion] = []

    init() {
        super.init()
        isHidden = true
        rows.axis = .vertical
        rows.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(rows)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .none
        note.font = .preferredFont(forTextStyle: .footnote)
        note.adjustsFontForContentSizeCategory = true
        note.textColor = .secondaryLabel
        note.numberOfLines = 2
        note.textAlignment = .center
        note.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scroll)
        content.addSubview(note)
        let fits = scroll.heightAnchor.constraint(equalTo: rows.heightAnchor)
        fits.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -6),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -6),
            rows.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            rows.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            rows.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            fits,
            scroll.heightAnchor.constraint(lessThanOrEqualToConstant: CGFloat(Self.visibleRows) * 52),
            note.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            note.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            note.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            content.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        accessibilityLabel = "Suggestions"
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows `suggestions`, or `message` when there are none; nil for both hides the card.
    /// Returns whether it appeared or went.
    @discardableResult
    func show(_ suggestions: [AgentComposerSuggestion]?, message: String? = nil) -> Bool {
        let hidden = suggestions == nil
        let changed = isHidden != hidden
        isHidden = hidden
        let suggestions = suggestions ?? []
        note.text = suggestions.isEmpty ? message : nil
        note.isHidden = note.text == nil
        guard suggestions != shown else { return changed }
        shown = suggestions
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for suggestion in suggestions {
            let row = SuggestionRow(suggestion)
            row.addAction(UIAction { [weak self] _ in self?.onChoose?(suggestion) }, for: .primaryActionTriggered)
            rows.addArrangedSubview(row)
        }
        scroll.contentOffset = .zero
        return changed
    }

    /// Completes the token with the first suggestion, as Return or Tab does from a keyboard.
    func chooseFirst() -> Bool {
        guard !isHidden, let first = shown.first else { return false }
        onChoose?(first)
        return true
    }
}

/// One suggestion: its icon, its name and what it is.
private final class SuggestionRow: UIControl {
    init(_ suggestion: AgentComposerSuggestion) {
        super.init(frame: .zero)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        let icon = UIImageView()
        switch suggestion.kind {
        case .file: icon.image = FileIcon.image(for: suggestion.title, mimeType: nil, side: 20)
        case .thread: icon.image = AppIcon.conversation.systemImage
        case .skill: icon.image = AppIcon.sparkles.systemImage
        case .command: icon.image = AppIcon.command.systemImage
        }
        icon.tintColor = .secondaryLabel
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let title = UILabel()
        title.text = suggestion.title
        title.font = suggestion.kind == .command || suggestion.kind == .skill
            ? UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .monospacedSystemFont(ofSize: 15, weight: .medium))
            : .preferredFont(forTextStyle: .subheadline)
        title.adjustsFontForContentSizeCategory = true
        title.lineBreakMode = .byTruncatingTail
        let detail = UILabel()
        detail.text = suggestion.detail
        detail.font = .preferredFont(forTextStyle: .caption1)
        detail.adjustsFontForContentSizeCategory = true
        detail.textColor = .secondaryLabel
        detail.lineBreakMode = suggestion.kind == .file ? .byTruncatingMiddle : .byTruncatingTail
        detail.isHidden = suggestion.detail.isEmpty
        let labels = UIStackView(arrangedSubviews: [title, detail])
        labels.axis = .vertical
        let row = UIStackView(arrangedSubviews: [icon, labels])
        row.spacing = 10
        row.alignment = .center
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            icon.widthAnchor.constraint(equalToConstant: 22),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = suggestion.title
        accessibilityValue = suggestion.detail
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? .tertiarySystemFill : .clear }
    }
}
