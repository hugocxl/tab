import UIKit

/// Find in a terminal's history: a search field, how many matches there
/// are, buttons to step to older and newer ones, and Done. It floats over the
/// top of the terminal in glass, so the Mac's terminal keeps its size.
final class TerminalFindBar: UIView, UISearchTextFieldDelegate {
    var onQueryChange: ((String) -> Void)?
    var onCaseChange: ((Bool) -> Void)?
    var onStep: ((_ older: Bool) -> Void)?
    var onDone: (() -> Void)?

    let field = UISearchTextField()
    private let counter = UILabel()
    private let olderButton = TerminalFindBar.button("chevron.up", label: "Older Match")
    private let newerButton = TerminalFindBar.button("chevron.down", label: "Newer Match")
    private let caseButton = TerminalFindBar.button("textformat", label: "Match Case")
    private let doneButton = UIButton(configuration: .glass())

    override init(frame: CGRect) {
        super.init(frame: frame)
        let glass = UIVisualEffectView(effect: UIGlassEffect())
        glass.cornerConfiguration = .capsule()
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        field.placeholder = "Find in Terminal"
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.returnKeyType = .search
        field.enablesReturnKeyAutomatically = true
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.delegate = self
        field.addAction(UIAction { [weak self] _ in
            self?.onQueryChange?(self?.field.text ?? "")
        }, for: .editingChanged)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        counter.font = .preferredFont(forTextStyle: .footnote)
        counter.adjustsFontForContentSizeCategory = true
        counter.textColor = .secondaryLabel
        counter.setContentHuggingPriority(.required, for: .horizontal)
        counter.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        olderButton.addAction(UIAction { [weak self] _ in self?.onStep?(true) }, for: .primaryActionTriggered)
        newerButton.addAction(UIAction { [weak self] _ in self?.onStep?(false) }, for: .primaryActionTriggered)
        caseButton.changesSelectionAsPrimaryAction = true
        caseButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            caseButton.accessibilityValue = caseButton.isSelected ? "On" : "Off"
            onCaseChange?(caseButton.isSelected)
        }, for: .primaryActionTriggered)
        caseButton.accessibilityValue = "Off"
        doneButton.configuration?.title = "Done"
        doneButton.configuration?.cornerStyle = .capsule
        doneButton.addAction(UIAction { [weak self] _ in self?.onDone?() }, for: .primaryActionTriggered)

        let row = UIStackView(arrangedSubviews: [field, counter, caseButton, olderButton, newerButton, doneButton])
        row.spacing = 4
        row.alignment = .center
        row.setCustomSpacing(8, after: field)
        row.setCustomSpacing(8, after: newerButton)
        row.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(row)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 4),
            row.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -4),
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
            doneButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        show(counter: "", hasMatches: false)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private static func button(_ symbol: String, label: String) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: symbol)
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        configuration.baseForegroundColor = .label
        let button = UIButton(configuration: configuration)
        button.accessibilityLabel = label
        button.largeContentTitle = label
        button.showsLargeContentViewer = true
        button.addInteraction(UILargeContentViewerInteraction())
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        return button
    }

    /// Shows the counter, and enables stepping once there is a match to step to.
    func show(counter text: String, hasMatches: Bool) {
        counter.text = text
        counter.isHidden = text.isEmpty
        olderButton.isEnabled = hasMatches
        newerButton.isEnabled = hasMatches
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        onStep?(true)
        return false
    }
}
