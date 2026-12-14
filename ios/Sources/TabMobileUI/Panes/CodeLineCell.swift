import TabCommon
import UIKit

/// One line of a read-only file or diff: a gutter of line numbers, then the
/// line, wrapped, in a monospaced font that follows Dynamic Type.
final class CodeLineCell: UITableViewCell {
    static let reuseIdentifier = "code-line"
    private let gutter = UILabel()
    private let line = UILabel()
    private var gutterWidth: NSLayoutConstraint!

    /// The code font at the reader's text size.
    static var font: UIFont { MarkdownRenderer.monospacedFont(for: .body, scale: 0.85) }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        gutter.textColor = TabTheme.fgDim
        gutter.textAlignment = .right
        gutter.setContentHuggingPriority(.required, for: .horizontal)
        line.numberOfLines = 0
        line.lineBreakMode = .byCharWrapping
        for view in [gutter, line] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        gutterWidth = gutter.widthAnchor.constraint(equalToConstant: 32)
        NSLayoutConstraint.activate([
            gutterWidth,
            gutter.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            gutter.firstBaselineAnchor.constraint(equalTo: line.firstBaselineAnchor),
            line.leadingAnchor.constraint(equalTo: gutter.trailingAnchor, constant: 10),
            line.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            line.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 1),
            line.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows `text` after `number`, the gutter `digits` characters wide so
    /// every line of the file starts at the same column.
    func configure(number: String, text: NSAttributedString, digits: Int, font: UIFont, background: UIColor = .clear) {
        gutter.font = font
        gutter.text = number
        line.attributedText = text.length == 0 ? NSAttributedString(string: " ", attributes: [.font: font]) : text
        gutterWidth.constant = ceil(("0" as NSString).size(withAttributes: [.font: font]).width * CGFloat(max(digits, 1)))
        backgroundColor = background
        isAccessibilityElement = true
    }
}
