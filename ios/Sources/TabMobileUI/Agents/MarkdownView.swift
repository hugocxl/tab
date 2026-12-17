import TabCommon
import TabMobileKit
import UIKit

/// A message's Markdown as a column of blocks: text, code blocks with their
/// language and a Copy button, tables, quotes, rules and `<details>` folds.
/// Updating keeps the views of blocks that stay the same kind, so a
/// streaming reply grows without flicker.
final class MarkdownView: UIView {
    /// Called when a fold opens or closes, so the list can resize the row.
    var onResize: (() -> Void)?
    private let stack = UIStackView()
    private var source: String?
    private var textColor: UIColor = .label
    private var textStyle: UIFont.TextStyle = .body
    /// The text size the blocks were drawn at; another one draws them again.
    private var category: UIContentSizeCategory?
    /// How many quotes and folds this view is inside; from
    /// `MarkdownBlock.maxDepth` on, they show as text.
    var depth = 0 {
        didSet { if depth != oldValue { source = nil } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ markdown: String, textColor: UIColor = .label, textStyle: UIFont.TextStyle = .body) {
        let size = UIApplication.shared.preferredContentSizeCategory
        guard markdown != source || textColor != self.textColor || textStyle != self.textStyle || size != category else { return }
        if category != nil, size != category { stack.arrangedSubviews.forEach { $0.removeFromSuperview() } }
        category = size
        source = markdown
        self.textColor = textColor
        self.textStyle = textStyle
        let blocks = MarkdownBlock.parse(markdown, depth: depth)
        for (index, block) in blocks.enumerated() {
            let existing = stack.arrangedSubviews
            if index < existing.count, let view = existing[index] as? MarkdownBlockView, view.accepts(block) {
                view.update(block, textColor: textColor, textStyle: textStyle)
                continue
            }
            // From the first block of another kind on, the views are new.
            for stale in existing.dropFirst(index) { stale.removeFromSuperview() }
            let view = Self.makeView(for: block)
            view.depth = depth
            view.onResize = { [weak self] in self?.onResize?() }
            view.update(block, textColor: textColor, textStyle: textStyle)
            stack.addArrangedSubview(view)
        }
        for stale in stack.arrangedSubviews.dropFirst(blocks.count) { stale.removeFromSuperview() }
    }

    private static func makeView(for block: MarkdownBlock) -> MarkdownBlockView {
        switch block {
        case .text: MarkdownTextBlockView()
        case .code: CodeBlockView()
        case .table: TableBlockView()
        case .quote: QuoteBlockView()
        case .rule: RuleBlockView()
        case .details: DetailsBlockView()
        }
    }
}

/// One block's view; it takes new content of its own kind in place.
class MarkdownBlockView: UIView {
    var onResize: (() -> Void)?
    /// How many quotes and folds the block is inside.
    var depth = 0
    func accepts(_ block: MarkdownBlock) -> Bool { false }
    func update(_ block: MarkdownBlock, textColor: UIColor, textStyle: UIFont.TextStyle) {}

    /// A hairline around the block that follows light and dark mode.
    func outline() {
        layer.borderWidth = 1 / max(1, traitCollection.displayScale)
        layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: MarkdownBlockView, _: UITraitCollection) in
            view.layer.borderColor = UIColor.separator.resolvedColor(with: view.traitCollection).cgColor
        }
    }

    func pin(_ view: UIView, insets: UIEdgeInsets = .zero) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.right),
        ])
    }
}

// MARK: Text

final class MarkdownTextBlockView: MarkdownBlockView {
    private let text = TranscriptTextView()
    private var shown: (String, UIColor, UIFont.TextStyle)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        pin(text)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func accepts(_ block: MarkdownBlock) -> Bool {
        if case .text = block { true } else { false }
    }

    override func update(_ block: MarkdownBlock, textColor: UIColor, textStyle: UIFont.TextStyle) {
        guard case .text(let markdown) = block else { return }
        if let shown, shown.0 == markdown, shown.1 == textColor, shown.2 == textStyle { return }
        shown = (markdown, textColor, textStyle)
        let size = UIApplication.shared.preferredContentSizeCategory.rawValue
        let key = "\(size)|\(textStyle.rawValue)|\(textColor.hash)|\(markdown)" as NSString
        if let cached = Self.cache.object(forKey: key) {
            text.attributedText = cached
            return
        }
        let rendered = MarkdownRenderer.render(markdown, textColor: textColor, textStyle: textStyle)
        Self.cache.setObject(rendered, forKey: key)
        text.attributedText = rendered
    }

    /// Forgets rendered text, as when the text size changes.
    static func clearCache() { cache.removeAllObjects() }

    /// Rows scrolling back into view reuse their text instead of parsing it again.
    private static let cache: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 400
        return cache
    }()
}

// MARK: Code

/// A fenced code block: its language and a Copy button over the code, which
/// keeps its lines and scrolls sideways.
final class CodeBlockView: MarkdownBlockView {
    private let language = UILabel()
    private let copy = UIButton(type: .system)
    private let code = UILabel()
    private let scroll = UIScrollView()
    private var shown: (String, String?, UIFont.TextStyle)?
    private var copyReset: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        outline()
        clipsToBounds = true

        language.font = .preferredFont(forTextStyle: .caption1)
        language.adjustsFontForContentSizeCategory = true
        language.textColor = .secondaryLabel
        copy.setImage(AppIcon.copy.systemImage, for: .normal)
        copy.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(textStyle: .caption1), forImageIn: .normal)
        copy.tintColor = .secondaryLabel
        copy.accessibilityLabel = "Copy Code"
        copy.addAction(UIAction { [weak self] _ in self?.copyCode() }, for: .primaryActionTriggered)
        copy.setContentHuggingPriority(.required, for: .horizontal)
        let header = UIStackView(arrangedSubviews: [language, copy])
        header.alignment = .center
        header.spacing = 8
        header.isLayoutMarginsRelativeArrangement = true
        header.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 6)
        let divider = UIView()
        divider.backgroundColor = .separator

        code.numberOfLines = 0
        code.lineBreakMode = .byClipping
        code.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.addSubview(code)

        let column = UIStackView(arrangedSubviews: [header, divider, scroll])
        column.axis = .vertical
        pin(column)
        NSLayoutConstraint.activate([
            divider.heightAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale)),
            header.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            copy.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),
            code.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 10),
            code.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -10),
            code.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 12),
            code.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -12),
            scroll.frameLayoutGuide.heightAnchor.constraint(equalTo: code.heightAnchor, constant: 20),
            code.widthAnchor.constraint(greaterThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -24),
        ])
        isAccessibilityElement = false
        code.isAccessibilityElement = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func accepts(_ block: MarkdownBlock) -> Bool {
        if case .code = block { true } else { false }
    }

    override func update(_ block: MarkdownBlock, textColor: UIColor, textStyle: UIFont.TextStyle) {
        guard case .code(let name, let text, _) = block else { return }
        if let shown, shown.0 == text, shown.1 == name, shown.2 == textStyle { return }
        shown = (text, name, textStyle)
        language.text = Self.title(name)
        code.attributedText = Self.highlighted(text, language: name, textStyle: textStyle)
        code.accessibilityLabel = (name.map { "\($0) code: " } ?? "Code: ") + text
    }

    static func title(_ language: String?) -> String {
        guard let language, !language.isEmpty else { return "Code" }
        let names = ["js": "JavaScript", "ts": "TypeScript", "tsx": "TSX", "jsx": "JSX", "py": "Python", "sh": "Shell",
                     "bash": "Bash", "zsh": "Zsh", "json": "JSON", "yml": "YAML", "yaml": "YAML", "md": "Markdown",
                     "html": "HTML", "css": "CSS", "sql": "SQL", "rb": "Ruby", "rs": "Rust", "cpp": "C++", "objc": "Objective-C",
                     "swift": "Swift", "go": "Go", "kt": "Kotlin", "toml": "TOML", "diff": "Diff", "console": "Console"]
        return names[language] ?? language.prefix(1).uppercased() + language.dropFirst()
    }

    static func highlighted(_ text: String, language: String?, textStyle: UIFont.TextStyle) -> NSAttributedString {
        let font = MarkdownRenderer.monospacedFont(for: textStyle, scale: 0.85)
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.1
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: UIColor.label, .paragraphStyle: style,
        ])
        for span in CodeHighlighter.spans(text, language: language) {
            let range = NSRange(location: span.location, length: span.length)
            switch span.token {
            case .comment: result.addAttribute(.foregroundColor, value: UIColor.secondaryLabel, range: range)
            case .string: result.addAttribute(.foregroundColor, value: UIColor.systemRed, range: range)
            case .number: result.addAttribute(.foregroundColor, value: UIColor.systemBlue, range: range)
            case .keyword:
                result.addAttributes([.foregroundColor: UIColor.systemPink, .font: font.withTraits(.traitBold)], range: range)
            case .type: result.addAttribute(.foregroundColor, value: UIColor.systemTeal, range: range)
            case .added:
                result.addAttributes([.foregroundColor: UIColor.systemGreen,
                                      .backgroundColor: UIColor.systemGreen.withAlphaComponent(0.12)], range: range)
            case .removed:
                result.addAttributes([.foregroundColor: UIColor.systemRed,
                                      .backgroundColor: UIColor.systemRed.withAlphaComponent(0.12)], range: range)
            case .hunk: result.addAttribute(.foregroundColor, value: UIColor.systemBlue, range: range)
            }
        }
        return result
    }

    private func copyCode() {
        UIPasteboard.general.string = shown?.0
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        copy.setImage(AppIcon.check.systemImage, for: .normal)
        copy.accessibilityLabel = "Copied"
        copyReset?.cancel()
        copyReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.copy.setImage(AppIcon.copy.systemImage, for: .normal)
            self?.copy.accessibilityLabel = "Copy Code"
        }
    }
}

// MARK: Table

/// A table in a rounded frame: a bold header row and hairlines between rows;
/// wide tables scroll sideways.
final class TableBlockView: MarkdownBlockView {
    private let scroll = UIScrollView()
    private let grid = TableGridView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        outline()
        clipsToBounds = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        grid.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(grid)
        pin(scroll)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            grid.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            grid.widthAnchor.constraint(greaterThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor),
            scroll.frameLayoutGuide.heightAnchor.constraint(equalTo: grid.heightAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func accepts(_ block: MarkdownBlock) -> Bool {
        if case .table = block { true } else { false }
    }

    override func update(_ block: MarkdownBlock, textColor: UIColor, textStyle: UIFont.TextStyle) {
        guard case .table(let table) = block else { return }
        grid.show(table, textColor: textColor)
    }
}

/// The table's cells, laid out by hand so every column lines up across rows.
final class TableGridView: UIView {
    private static let padding = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
    private static let maximumColumnWidth: CGFloat = 260
    private var table: MarkdownTable?
    private var labels: [[UILabel]] = []
    private var rowBackgrounds: [UIView] = []
    private var separators: [UIView] = []
    private var columnWidths: [CGFloat] = []
    private var rowHeights: [CGFloat] = []

    func show(_ table: MarkdownTable, textColor: UIColor) {
        guard table != self.table else { return }
        self.table = table
        labels.flatMap { $0 }.forEach { $0.removeFromSuperview() }
        rowBackgrounds.forEach { $0.removeFromSuperview() }
        separators.forEach { $0.removeFromSuperview() }
        labels = []
        rowBackgrounds = []
        separators = []
        let rows = [table.header] + table.rows
        for (rowIndex, row) in rows.enumerated() {
            let background = UIView()
            background.backgroundColor = rowIndex == 0 ? .tertiarySystemFill : .clear
            addSubview(background)
            rowBackgrounds.append(background)
            if rowIndex > 0 {
                let separator = UIView()
                separator.backgroundColor = .separator
                addSubview(separator)
                separators.append(separator)
            }
            var line: [UILabel] = []
            for (column, cell) in row.enumerated() {
                let label = UILabel()
                label.numberOfLines = 0
                let rendered = NSMutableAttributedString(attributedString: MarkdownRenderer.render(
                    cell, textColor: textColor, textStyle: .subheadline))
                let range = NSRange(location: 0, length: rendered.length)
                if rowIndex == 0 {
                    rendered.enumerateAttribute(.font, in: range) { value, subrange, _ in
                        if let font = value as? UIFont { rendered.addAttribute(.font, value: font.withTraits(.traitBold), range: subrange) }
                    }
                }
                let style = NSMutableParagraphStyle()
                style.alignment = switch table.alignments[min(column, table.alignments.count - 1)] {
                case .leading: .natural
                case .center: .center
                case .trailing: .right
                }
                rendered.addAttribute(.paragraphStyle, value: style, range: range)
                label.attributedText = rendered
                addSubview(label)
                line.append(label)
            }
            labels.append(line)
        }
        measure()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    private func measure() {
        let columns = table?.header.count ?? 0
        columnWidths = Array(repeating: 40, count: columns)
        let unlimited = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        for row in labels {
            for (column, label) in row.enumerated() where column < columns {
                let width = min(Self.maximumColumnWidth, ceil(label.sizeThatFits(unlimited).width))
                columnWidths[column] = max(columnWidths[column], width)
            }
        }
        rowHeights = labels.map { row in
            row.enumerated().map { column, label in
                ceil(label.sizeThatFits(CGSize(width: columnWidths[min(column, columns - 1)], height: .greatestFiniteMagnitude)).height)
            }.max() ?? 0
        }
    }

    override var intrinsicContentSize: CGSize {
        let padding = Self.padding
        let width = columnWidths.reduce(0) { $0 + $1 + padding.left + padding.right }
        let height = rowHeights.reduce(0) { $0 + $1 + padding.top + padding.bottom }
        return CGSize(width: width, height: height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let padding = Self.padding
        // Spare width goes to the columns evenly, so a narrow table fills its frame.
        let natural = intrinsicContentSize.width
        let extra = columnWidths.isEmpty ? 0 : max(0, bounds.width - natural) / CGFloat(columnWidths.count)
        var y: CGFloat = 0
        for (rowIndex, row) in labels.enumerated() {
            let height = rowHeights[rowIndex] + padding.top + padding.bottom
            rowBackgrounds[rowIndex].frame = CGRect(x: 0, y: y, width: bounds.width, height: height)
            if rowIndex > 0 {
                separators[rowIndex - 1].frame = CGRect(x: 0, y: y, width: bounds.width, height: 1 / max(1, traitCollection.displayScale))
            }
            var x: CGFloat = 0
            for (column, label) in row.enumerated() where column < columnWidths.count {
                let width = columnWidths[column] + extra
                label.frame = CGRect(x: x + padding.left, y: y + padding.top, width: width, height: rowHeights[rowIndex])
                x += width + padding.left + padding.right
            }
            y += height
        }
    }
}

// MARK: Quote, rule and fold

final class QuoteBlockView: MarkdownBlockView {
    let body = MarkdownView()

    override var depth: Int {
        didSet { body.depth = depth + 1 }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let bar = UIView()
        bar.backgroundColor = .tertiaryLabel
        bar.layer.cornerRadius = 1.5
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        pin(body, insets: UIEdgeInsets(top: 0, left: 15, bottom: 0, right: 0))
        body.onResize = { [weak self] in self?.onResize?() }
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor),
            bar.widthAnchor.constraint(equalToConstant: 3),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func accepts(_ block: MarkdownBlock) -> Bool {
        if case .quote = block { true } else { false }
    }

    override func update(_ block: MarkdownBlock, textColor: UIColor, textStyle: UIFont.TextStyle) {
        guard case .quote(let markdown) = block else { return }
        body.show(markdown, textColor: .secondaryLabel, textStyle: textStyle)
    }
}

final class RuleBlockView: MarkdownBlockView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        let line = UIView()
        line.backgroundColor = .separator
        pin(line, insets: UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0))
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func accepts(_ block: MarkdownBlock) -> Bool { block == .rule }
}

/// `<details>`: its summary as a row that opens and closes the body.
final class DetailsBlockView: MarkdownBlockView {
    private let toggle = UIButton(type: .system)
    let body = MarkdownView()
    private var open: Bool?

    override var depth: Int {
        didSet { body.depth = depth + 1 }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        var configuration = UIButton.Configuration.plain()
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
        configuration.imagePadding = 8
        configuration.baseForegroundColor = .label
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .caption1, scale: .small)
        toggle.configuration = configuration
        toggle.contentHorizontalAlignment = .leading
        toggle.addAction(UIAction { [weak self] _ in self?.flip() }, for: .primaryActionTriggered)
        body.onResize = { [weak self] in self?.onResize?() }
        let column = UIStackView(arrangedSubviews: [toggle, body])
        column.axis = .vertical
        column.spacing = 4
        pin(column)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func accepts(_ block: MarkdownBlock) -> Bool {
        if case .details = block { true } else { false }
    }

    override func update(_ block: MarkdownBlock, textColor: UIColor, textStyle: UIFont.TextStyle) {
        guard case .details(let summary, let markdown, let initiallyOpen) = block else { return }
        if open == nil { open = initiallyOpen }
        toggle.configuration?.attributedTitle = AttributedString(summary, attributes: AttributeContainer([
            .font: UIFont.preferredFont(forTextStyle: .subheadline).withTraits(.traitBold),
        ]))
        body.show(markdown, textColor: textColor, textStyle: textStyle)
        apply()
    }

    private func flip() {
        open = !(open ?? false)
        UISelectionFeedbackGenerator().selectionChanged()
        apply()
        onResize?()
    }

    private func apply() {
        let open = open ?? false
        toggle.configuration?.image = UIImage(systemName: open ? "chevron.down" : "chevron.right")
        toggle.accessibilityHint = open ? "Hides the details" : "Shows the details"
        body.isHidden = !open
    }
}
