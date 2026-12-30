import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// Opens another conversation from a `tab-thread://` link in a reply; the agent pane
/// takes it from the responder chain.
@MainActor
protocol AgentThreadOpening: AnyObject {
    func openThread(_ link: AgentThreadLink)
}

/// A text view that sizes to its text and keeps selection and links. A link to another
/// conversation opens it in Tab; other links open as usual.
final class TranscriptTextView: UITextView, UITextViewDelegate {
    /// Inline code's pills, behind the text.
    private let pills = CAShapeLayer()

    init() {
        super.init(frame: .zero, textContainer: nil)
        layer.insertSublayer(pills, at: 0)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: TranscriptTextView, _: UITraitCollection) in
            view.setNeedsLayout()
        }
        isEditable = false
        isScrollEnabled = false
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        adjustsFontForContentSizeCategory = true
        linkTextAttributes = [.foregroundColor: UIColor.tintColor]
        setContentCompressionResistancePriority(.required, for: .vertical)
        delegate = self
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var attributedText: NSAttributedString! {
        didSet { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        drawPills()
    }

    /// One rounded rect per line each code span covers, reaching into the room kerning left.
    private func drawPills() {
        let path = CGMutablePath()
        if let manager = textLayoutManager, let content = manager.textContentManager, let text = attributedText, text.length > 0 {
            manager.ensureLayout(for: manager.documentRange)
            text.enumerateAttribute(.tabInlineCode, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                guard value != nil,
                      let start = content.location(content.documentRange.location, offsetBy: range.location),
                      let end = content.location(start, offsetBy: range.length),
                      let segment = NSTextRange(location: start, end: end) else { return }
                let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont
                manager.enumerateTextSegments(in: segment, type: .standard, options: []) { _, frame, _, _ in
                    guard frame.width > 0 else { return true }
                    let height = font.map { ceil($0.lineHeight) + 2 } ?? frame.height
                    // The kerning after the span's last glyph, which the segment leaves out, holds
                    // the pill's room; a line the span wraps onto starts at its edge.
                    let leading = frame.minX >= InlineCodePill.padding ? InlineCodePill.padding : 0
                    let rect = CGRect(x: frame.minX - leading + textContainerInset.left,
                                      y: frame.midY - height / 2 + textContainerInset.top,
                                      width: frame.width + leading + InlineCodePill.padding, height: height)
                    path.addRoundedRect(in: rect, cornerWidth: InlineCodePill.radius, cornerHeight: InlineCodePill.radius)
                    return true
                }
            }
        }
        pills.path = path
        pills.fillColor = InlineCodePill.fill.resolvedColor(with: traitCollection).cgColor
    }

    func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
        guard case .link(let url) = textItem.content else { return defaultAction }
        guard LinkPolicy.isTranscriptLink(url) else { return nil }
        guard let link = AgentThreadLink(url) else { return defaultAction }
        return UIAction(title: "Open Conversation") { [weak self] _ in self?.open(link) }
    }

    func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem,
                  defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
        guard case .link(let url) = textItem.content else { return UITextItem.MenuConfiguration(menu: defaultMenu) }
        guard LinkPolicy.isTranscriptLink(url) else { return nil }
        guard let link = AgentThreadLink(url) else {
            return UITextItem.MenuConfiguration(menu: defaultMenu)
        }
        return UITextItem.MenuConfiguration(menu: UIMenu(children: [
            UIAction(title: "Open Conversation", image: AppIcon.conversation.systemImage) { [weak self] _ in self?.open(link) },
        ]))
    }

    private func open(_ link: AgentThreadLink) {
        var responder: UIResponder? = self
        while let current = responder {
            if let opener = current as? AgentThreadOpening {
                opener.openThread(link)
                return
            }
            responder = current.next
        }
    }
}

/// A user message in a quiet bubble on the trailing side, its images above it. A long one
/// folds, so the conversation stays easy to scan.
final class UserMessageCell: UICollectionViewCell {
    private static let foldedLines = 8
    private static let padding = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
    /// How much of the column a bubble may take.
    private static let widthShare: CGFloat = 0.85

    private let bubble = UIView()
    private let text = TranscriptTextView()
    private let more = UIButton(configuration: .plain())
    private let images = MessageImagesView()
    private var expanded = false
    /// Shows the whole message, or folds it again.
    var onToggle: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        bubble.backgroundColor = .secondarySystemBackground
        bubble.layer.cornerRadius = 20
        bubble.layer.cornerCurve = .continuous
        text.textContainer.lineBreakMode = .byTruncatingTail
        more.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 0, bottom: 2, trailing: 0)
        more.configuration?.baseForegroundColor = .secondaryLabel
        more.contentHorizontalAlignment = .leading
        more.contentVerticalAlignment = .bottom
        more.addAction(UIAction { [weak self] _ in self?.onToggle?() }, for: .primaryActionTriggered)
        let body = UIStackView(arrangedSubviews: [text, more])
        body.axis = .vertical
        body.alignment = .leading
        body.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(body)
        let stack = UIStackView(arrangedSubviews: [images, bubble])
        stack.axis = .vertical
        stack.alignment = .trailing
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        let padding = Self.padding
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            stack.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: column.widthAnchor, multiplier: Self.widthShare),
            body.topAnchor.constraint(equalTo: bubble.topAnchor, constant: padding.top),
            body.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -padding.bottom),
            body.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: padding.leading),
            body.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -padding.trailing),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// `image` gives an attached image once it has loaded, else nil.
    func configure(_ item: AgentChatItem, expanded: Bool, image: (AgentChatAttachmentDescriptor) -> UIImage?) {
        self.expanded = expanded
        let attachments = item.attachments ?? []
        let pictures = attachments.filter { $0.mimeType.hasPrefix("image/") }
        let files = attachments.filter { !$0.mimeType.hasPrefix("image/") }.map { "📎 \($0.name)" }.joined(separator: "\n")
        let body = [item.text, files].filter { !$0.isEmpty }.joined(separator: "\n")
        text.attributedText = Self.render(body)
        var title = AttributedString(expanded ? "Show less" : "Show full message")
        title.font = .preferredFont(forTextStyle: .footnote)
        more.configuration?.attributedTitle = title
        bubble.isHidden = body.isEmpty
        images.show(pictures.map { ($0, image($0)) })
        images.isHidden = pictures.isEmpty
    }

    /// What was typed, as typed, with quotes of the agent's replies set apart in gray and
    /// links to conversations as chips.
    private static func render(_ body: String) -> NSAttributedString {
        let font = UIFont.preferredFont(forTextStyle: .body)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = MarkdownRenderer.lineSpacing(font)
        let result = NSMutableAttributedString()
        func append(_ string: String, _ color: UIColor) {
            result.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        for part in AgentAssistantCitation.parts(of: body) {
            switch part {
            case .text(let string):
                // What follows a quote starts its own line.
                let afterQuote = result.length > 0
                let words = afterQuote ? String(string.drop(while: \.isWhitespace)) : string
                if afterQuote, !words.isEmpty { append("\n", .label) }
                append(words, .label)
            case .quote(let citation):
                if result.length > 0 { append("\n", .label) }
                append("“\(citation.text.trimmingCharacters(in: .whitespacesAndNewlines))”", .secondaryLabel)
                if let comment = citation.comment, !comment.isEmpty { append("\n" + comment, .label) }
            }
        }
        for match in result.string.matches(of: #/\[([^\]\n]*)\]\((tab-thread://[^\s)]+)\)/#).reversed() {
            guard let url = URL(string: String(match.2)), AgentThreadLink(url) != nil else { continue }
            let range = NSRange(match.range, in: result.string)
            result.replaceCharacters(in: range, with: NSAttributedString(string: String(match.1), attributes: [
                .font: font, .foregroundColor: UIColor.label, .paragraphStyle: style, .link: url,
            ]))
        }
        MarkdownRenderer.chipThreadLinks(result, font: font)
        return result
    }

    /// Whether the message is long depends on the width the list gives it.
    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let column = min(attributes.size.width - 2 * ReadableColumn.margin, ReadableColumn.maximumWidth)
        let width = column * Self.widthShare - Self.padding.leading - Self.padding.trailing
        let font = UIFont.preferredFont(forTextStyle: .body)
        let line = font.lineHeight + MarkdownRenderer.lineSpacing(font)
        let height = text.attributedText.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                      options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height
        // Folding away a line or two isn't worth a button.
        let isLong = height > line * CGFloat(Self.foldedLines + 2)
        more.isHidden = !isLong
        let lines = isLong && !expanded ? Self.foldedLines : 0
        if text.textContainer.maximumNumberOfLines != lines {
            text.textContainer.maximumNumberOfLines = lines
            text.invalidateIntrinsicContentSize()
        }
        return super.preferredLayoutAttributesFitting(attributes)
    }
}

/// A message's images: one keeps its own shape, several share a two-column
/// grid of 4:3 tiles, as on the desktop. A tile waits with a placeholder
/// until its image loads.
final class MessageImagesView: UIView {
    private static let maximumWidth: CGFloat = 280
    private static let singleMaximumHeight: CGFloat = 260
    private static let gap: CGFloat = 6
    private var tiles: [UIImageView] = []
    private var size = CGSize.zero

    func show(_ images: [(AgentChatAttachmentDescriptor, UIImage?)]) {
        while tiles.count < images.count {
            let tile = UIImageView()
            tile.contentMode = .scaleAspectFill
            tile.clipsToBounds = true
            tile.layer.cornerRadius = 12
            tile.layer.cornerCurve = .continuous
            tile.backgroundColor = .tertiarySystemFill
            tile.isAccessibilityElement = true
            addSubview(tile)
            tiles.append(tile)
        }
        for (index, tile) in tiles.enumerated() {
            tile.isHidden = index >= images.count
            guard index < images.count else { continue }
            tile.image = images[index].1
            tile.accessibilityLabel = images[index].0.name
        }
        let next = Self.size(images.map(\.1))
        if next != size {
            size = next
            invalidateIntrinsicContentSize()
        }
        setNeedsLayout()
    }

    private static func size(_ images: [UIImage?]) -> CGSize {
        guard let first = images.first else { return .zero }
        let width = maximumWidth
        if images.count == 1 {
            let ratio = first.map { $0.size.width / max(1, $0.size.height) } ?? 4.0 / 3.0
            let height = min(singleMaximumHeight, width / max(0.01, ratio))
            return CGSize(width: max(96, min(width, ceil(height * ratio))), height: max(64, ceil(height)))
        }
        let cell = cellSize(width: width)
        let rows = CGFloat((images.count + 1) / 2)
        return CGSize(width: width, height: rows * cell.height + (rows - 1) * gap)
    }

    private static func cellSize(width: CGFloat) -> CGSize {
        let cellWidth = floor((width - gap) / 2)
        return CGSize(width: cellWidth, height: floor(cellWidth * 0.75))
    }

    override var intrinsicContentSize: CGSize { size }

    override func layoutSubviews() {
        super.layoutSubviews()
        let shown = tiles.filter { !$0.isHidden }
        if shown.count == 1 {
            shown[0].frame = bounds
            return
        }
        let cell = Self.cellSize(width: bounds.width)
        for (index, tile) in shown.enumerated() {
            let column = CGFloat(index % 2), row = CGFloat(index / 2)
            // Rows fill from the trailing side, as the bubble does.
            let x = shown.count % 2 == 1 && index == shown.count - 1
                ? bounds.width - cell.width : column * (cell.width + Self.gap)
            tile.frame = CGRect(x: x, y: row * (cell.height + Self.gap), width: cell.width, height: cell.height)
        }
    }
}

/// The agent's reply, as Markdown across the full width.
final class AssistantMessageCell: UICollectionViewCell {
    private let body = MarkdownView()
    var onResize: (() -> Void)? {
        get { body.onResize }
        set { body.onResize = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        body.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            body.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            body.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: column.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ markdown: String) {
        body.show(markdown)
    }
}

/// A proposed plan: a card with its status and a Copy button over the plan's Markdown.
final class PlanCell: UICollectionViewCell {
    private let status = PaddedLabel()
    private let copy = UIButton(type: .system)
    private let body = MarkdownView()
    private var markdown = ""
    var onResize: (() -> Void)? {
        get { body.onResize }
        set { body.onResize = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        let card = UIView()
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 18
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false

        let icon = UIImageView(image: AppIcon.fileText.systemImage)
        icon.tintColor = .secondaryLabel
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let title = UILabel()
        title.text = "Plan"
        title.font = .preferredFont(forTextStyle: .headline)
        title.adjustsFontForContentSizeCategory = true
        title.setContentHuggingPriority(.required, for: .horizontal)
        status.font = .preferredFont(forTextStyle: .caption1).withTraits(.traitBold)
        status.adjustsFontForContentSizeCategory = true
        status.setContentHuggingPriority(.required, for: .horizontal)
        copy.setImage(AppIcon.copy.systemImage, for: .normal)
        copy.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(textStyle: .footnote), forImageIn: .normal)
        copy.tintColor = .secondaryLabel
        copy.accessibilityLabel = "Copy Plan"
        copy.addAction(UIAction { [weak self] _ in self?.copyPlan() }, for: .primaryActionTriggered)
        copy.setContentHuggingPriority(.required, for: .horizontal)
        let header = UIStackView(arrangedSubviews: [icon, title, status, UIView(), copy])
        header.spacing = 8
        header.alignment = .center
        let divider = UIView()
        divider.backgroundColor = .separator
        let stack = UIStackView(arrangedSubviews: [header, divider, body])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            card.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            divider.heightAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale)),
            copy.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),
            copy.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ item: AgentChatItem) {
        markdown = (item.detail ?? item.text).trimmingCharacters(in: .whitespacesAndNewlines)
        let state = AgentPlanStatus(item.workContext?.planStatus)
        let color: UIColor = switch state {
        case .proposed, .active: .tintColor
        case .completed: .systemGreen
        case .superseded: .secondaryLabel
        }
        status.text = state.title
        status.textColor = color
        status.backgroundColor = color.withAlphaComponent(0.14)
        status.accessibilityLabel = "Plan status: \(state.title)"
        let streaming = !item.isComplete || item.workContext?.sourceStatus == "running"
        copy.isEnabled = !streaming && !markdown.isEmpty
        body.show(markdown.isEmpty ? "_Writing the plan…_" : markdown)
    }

    private func copyPlan() {
        UIPasteboard.general.string = markdown + "\n"
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        copy.setImage(AppIcon.check.systemImage, for: .normal)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.copy.setImage(AppIcon.copy.systemImage, for: .normal)
        }
    }
}

/// The agent's task list: one glyph per step, done steps struck through, and
/// the progress in the header.
final class TodoCell: UICollectionViewCell {
    private let progress = UILabel()
    private let explanation = UILabel()
    private let steps = UIStackView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        let card = UIView()
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 18
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        let icon = UIImageView(image: AppIcon.listTodo.systemImage)
        icon.tintColor = .secondaryLabel
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let title = UILabel()
        title.text = "Tasks"
        title.font = .preferredFont(forTextStyle: .headline)
        title.adjustsFontForContentSizeCategory = true
        title.setContentHuggingPriority(.required, for: .horizontal)
        progress.font = .preferredFont(forTextStyle: .footnote)
        progress.adjustsFontForContentSizeCategory = true
        progress.textColor = .secondaryLabel
        progress.textAlignment = .right
        let header = UIStackView(arrangedSubviews: [icon, title, progress])
        header.spacing = 8
        header.alignment = .center
        explanation.font = .preferredFont(forTextStyle: .footnote)
        explanation.adjustsFontForContentSizeCategory = true
        explanation.textColor = .secondaryLabel
        explanation.numberOfLines = 0
        steps.axis = .vertical
        steps.spacing = 8
        let stack = UIStackView(arrangedSubviews: [header, explanation, steps])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            card.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ list: AgentTodoList) {
        progress.text = list.progress
        explanation.text = list.explanation
        explanation.isHidden = list.explanation == nil
        steps.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for step in list.steps {
            steps.addArrangedSubview(Self.row(step))
        }
    }

    private static func row(_ step: AgentTodoList.Step) -> UIView {
        let glyph = UIImageView()
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline)
        glyph.setContentHuggingPriority(.required, for: .horizontal)
        glyph.setContentCompressionResistancePriority(.required, for: .horizontal)
        let label = UILabel()
        label.numberOfLines = 0
        label.adjustsFontForContentSizeCategory = true
        var attributes: [NSAttributedString.Key: Any] = [.font: UIFont.preferredFont(forTextStyle: .subheadline)]
        switch step.status {
        case .pending:
            glyph.image = AppIcon.circle.systemImage
            glyph.tintColor = .tertiaryLabel
            attributes[.foregroundColor] = UIColor.label
        case .running:
            glyph.image = AppIcon.circleDashed.systemImage
            glyph.tintColor = .tintColor
            glyph.addSymbolEffect(.rotate, options: .repeat(.continuous))
            attributes[.foregroundColor] = UIColor.label
            attributes[.font] = UIFont.preferredFont(forTextStyle: .subheadline).withTraits(.traitBold)
        case .completed:
            glyph.image = AppIcon.circleCheck.systemImage
            glyph.tintColor = .systemGreen
            attributes[.foregroundColor] = UIColor.secondaryLabel
            attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        label.attributedText = NSAttributedString(string: step.text, attributes: attributes)
        let row = UIStackView(arrangedSubviews: [glyph, label])
        row.spacing = 10
        row.alignment = .firstBaseline
        row.isAccessibilityElement = true
        row.accessibilityLabel = step.text
        row.accessibilityValue = switch step.status {
        case .pending: "To do"
        case .running: "In progress"
        case .completed: "Done"
        }
        return row
    }
}

/// A label with room around its text, as a status pill.
final class PaddedLabel: UILabel {
    var insets = UIEdgeInsets(top: 2, left: 8, bottom: 2, right: 8)

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 9
        layer.cornerCurve = .continuous
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + insets.left + insets.right, height: size.height + insets.top + insets.bottom)
    }
}

/// One tool step as a quiet line, "Ran git push". A running step spins; a failed one says
/// so. Tap to see the command and its output.
final class ToolCell: UICollectionViewCell {
    private let line = StepLineView()
    private let detail = UILabel()
    private let detailBox = UIView()
    private var leading: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        detail.numberOfLines = 0
        detail.adjustsFontForContentSizeCategory = true
        detail.translatesAutoresizingMaskIntoConstraints = false
        detailBox.backgroundColor = .secondarySystemBackground
        detailBox.layer.cornerRadius = 12
        detailBox.layer.cornerCurve = .continuous
        detailBox.addSubview(detail)
        let stack = UIStackView(arrangedSubviews: [line, detailBox])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        leading = stack.leadingAnchor.constraint(equalTo: column.leadingAnchor)
        NSLayoutConstraint.activate([
            leading,
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            stack.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            detail.topAnchor.constraint(equalTo: detailBox.topAnchor, constant: 10),
            detail.bottomAnchor.constraint(equalTo: detailBox.bottomAnchor, constant: -10),
            detail.leadingAnchor.constraint(equalTo: detailBox.leadingAnchor, constant: 12),
            detail.trailingAnchor.constraint(equalTo: detailBox.trailingAnchor, constant: -12),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// `nested` when the step shows inside its group.
    func configure(_ item: AgentChatItem, expanded: Bool, nested: Bool) {
        let step = ToolStep(item)
        let sentence = NSMutableAttributedString(string: step.sentence, attributes: [
            .font: UIFont.preferredFont(forTextStyle: .subheadline), .foregroundColor: UIColor.secondaryLabel,
        ])
        let counts = UIFont.preferredFont(forTextStyle: .footnote)
        if let additions = step.additions, additions > 0 {
            sentence.append(NSAttributedString(string: "  +\(additions)", attributes: [.font: counts, .foregroundColor: UIColor.systemGreen]))
        }
        if let deletions = step.deletions, deletions > 0 {
            sentence.append(NSAttributedString(string: "  −\(deletions)", attributes: [.font: counts, .foregroundColor: UIColor.systemRed]))
        }
        line.label.attributedText = sentence
        let state = item.tool?.status ?? (item.isComplete ? .completed : .running)
        let status: StepLineView.Status = switch state {
        case .running: .running
        case .completed: .none
        case .failed: .failed
        case .denied, .interrupted: .stopped
        }
        line.show(icon: Self.icon(item.tool?.category), status: status, expanded: expanded)
        leading.constant = nested ? StepLineView.indent : 0
        let shown = expanded ? Self.detail(item, step: step) : nil
        detailBox.isHidden = shown == nil
        detail.attributedText = shown

        accessibilityLabel = sentence.string
        accessibilityValue = [state == .failed ? "Failed" : nil, shown?.string].compactMap { $0 }.joined(separator: ". ")
        accessibilityHint = expanded ? "Hides the output" : "Shows the output"
    }

    static func icon(_ category: AgentToolActivity.Category?) -> AppIcon {
        switch category {
        case .command: .terminal
        case .read: .eye
        case .search: .search
        case .edit: .pencil
        case .web: .globe
        case .subagent: .cpu
        default: .wrench
        }
    }

    /// The most lines an open step shows; the rest is counted.
    static let detailLineLimit = 60

    /// For a command, the command and then its output; for an edit, the
    /// file and its diff with tinted lines; otherwise the output, or the
    /// tool's input when it has none.
    private static func detail(_ item: AgentChatItem, step: ToolStep) -> NSAttributedString? {
        let tool = item.tool
        let mono = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .monospacedSystemFont(ofSize: 12, weight: .regular))
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        let changes = tool?.fileChanges ?? []
        let diff = tool?.fileChangeDetails?.diff ?? changes.compactMap(\.diff).first
        if let diff, !diff.isEmpty {
            if let path = tool?.fileChangeDetails?.fileName ?? changes.first?.path {
                result.append(NSAttributedString(string: path + "\n", attributes: [
                    .font: UIFont.preferredFont(forTextStyle: .caption1).withTraits(.traitBold),
                    .foregroundColor: UIColor.label, .paragraphStyle: paragraph,
                ]))
            }
            let lines = diff.trimmingCharacters(in: .newlines).split(separator: "\n", omittingEmptySubsequences: false).filter {
                !($0.hasPrefix("diff --git") || $0.hasPrefix("index ") || $0.hasPrefix("+++ ") || $0.hasPrefix("--- "))
            }
            for line in lines.prefix(detailLineLimit) {
                var attributes: [NSAttributedString.Key: Any] = [.font: mono, .paragraphStyle: paragraph]
                switch line.first {
                case "+":
                    attributes[.foregroundColor] = UIColor.systemGreen
                    attributes[.backgroundColor] = UIColor.systemGreen.withAlphaComponent(0.12)
                case "-":
                    attributes[.foregroundColor] = UIColor.systemRed
                    attributes[.backgroundColor] = UIColor.systemRed.withAlphaComponent(0.12)
                case "@": attributes[.foregroundColor] = UIColor.systemBlue
                default: attributes[.foregroundColor] = UIColor.secondaryLabel
                }
                result.append(NSAttributedString(string: line + "\n", attributes: attributes))
            }
            if result.string.hasSuffix("\n") { result.deleteCharacters(in: NSRange(location: result.length - 1, length: 1)) }
            appendMore(lines.count - detailLineLimit, to: result)
            if changes.count > 1 {
                result.append(NSAttributedString(string: "\n+ \(changes.count - 1) more files", attributes: [
                    .font: UIFont.preferredFont(forTextStyle: .caption1), .foregroundColor: UIColor.secondaryLabel,
                ]))
            }
            return result
        }
        if let command = step.command {
            result.append(NSAttributedString(string: "$ " + command, attributes: [
                .font: mono.withTraits(.traitBold), .foregroundColor: UIColor.label, .paragraphStyle: paragraph,
            ]))
        }
        if let results = tool?.fileSearchDetails?.results, !results.isEmpty {
            for (index, match) in results.prefix(detailLineLimit / 2).enumerated() {
                if index > 0 { result.append(NSAttributedString(string: "\n")) }
                let place = match.line.map { "\(match.fileName):\($0)" } ?? match.fileName
                result.append(NSAttributedString(string: place, attributes: [
                    .font: mono.withTraits(.traitBold), .foregroundColor: UIColor.label, .paragraphStyle: paragraph,
                ]))
                if let preview = match.preview?.trimmingCharacters(in: .whitespaces), !preview.isEmpty {
                    result.append(NSAttributedString(string: "\n" + preview, attributes: [
                        .font: mono, .foregroundColor: UIColor.secondaryLabel, .paragraphStyle: paragraph,
                    ]))
                }
            }
            appendMore(results.count - detailLineLimit / 2, to: result, noun: "result")
            return result
        }
        if let pages = tool?.webResults, !pages.isEmpty {
            let body = UIFont.preferredFont(forTextStyle: .footnote)
            for (index, page) in pages.prefix(10).enumerated() {
                if index > 0 { result.append(NSAttributedString(string: "\n\n", attributes: [.font: body])) }
                var title: [NSAttributedString.Key: Any] = [.font: body.withTraits(.traitBold), .foregroundColor: UIColor.label]
                if let url = page.url.flatMap(URL.init(string:)), LinkPolicy.isTranscriptLink(url) { title[.link] = url }
                result.append(NSAttributedString(string: page.title ?? page.url ?? "Result", attributes: title))
                if let url = page.url {
                    result.append(NSAttributedString(string: "\n" + ToolStep.site(url), attributes: [
                        .font: UIFont.preferredFont(forTextStyle: .caption1), .foregroundColor: UIColor.tintColor,
                    ]))
                }
                if let snippet = page.snippet?.trimmingCharacters(in: .whitespacesAndNewlines), !snippet.isEmpty {
                    result.append(NSAttributedString(string: "\n" + snippet.prefix(280), attributes: [
                        .font: UIFont.preferredFont(forTextStyle: .caption1), .foregroundColor: UIColor.secondaryLabel,
                    ]))
                }
            }
            appendMore(pages.count - 10, to: result, noun: "result")
            return result
        }
        var output = (tool?.output ?? item.detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if output.isEmpty, step.command == nil, let input = prettyInput(tool?.input) { output = input }
        if !output.isEmpty {
            if result.length > 0 { result.append(NSAttributedString(string: "\n\n", attributes: [.font: mono])) }
            let lines = output.prefix(12_000).split(separator: "\n", omittingEmptySubsequences: false)
            result.append(NSAttributedString(string: lines.prefix(detailLineLimit).joined(separator: "\n"), attributes: [
                .font: mono, .foregroundColor: UIColor.secondaryLabel, .paragraphStyle: paragraph,
            ]))
            appendMore(lines.count - detailLineLimit, to: result)
        }
        if let code = tool?.exitCode, code != 0 {
            result.append(NSAttributedString(string: "\n\nExit code \(code)", attributes: [
                .font: UIFont.preferredFont(forTextStyle: .caption1).withTraits(.traitBold), .foregroundColor: UIColor.systemRed,
            ]))
        }
        return result.length == 0 ? nil : result
    }

    private static func appendMore(_ hidden: Int, to text: NSMutableAttributedString, noun: String = "line") {
        guard hidden > 0 else { return }
        let more = "\n… \(hidden) more \(noun)\(hidden == 1 ? "" : "s")" + (noun == "line" ? " · Long press to copy all" : "")
        text.append(NSAttributedString(string: more,
                                       attributes: [.font: UIFont.preferredFont(forTextStyle: .caption1),
                                                    .foregroundColor: UIColor.tertiaryLabel]))
    }

    /// A tool's JSON input as indented `key: value` lines.
    private static func prettyInput(_ input: String?) -> String? {
        guard let input, let data = input.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], !object.isEmpty else { return nil }
        return object.keys.sorted().map { key in
            let value = object[key]
            let text: String
            if let string = value as? String {
                text = string
            } else if let value, JSONSerialization.isValidJSONObject(value),
                      let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) {
                text = String(decoding: data, as: UTF8.self)
            } else {
                text = value.map { "\($0)" } ?? "null"
            }
            return "\(key): \(text)"
        }.joined(separator: "\n")
    }
}

/// The agent's reasoning, a quiet line until tapped; open, it reads as small Markdown.
final class ThinkingCell: UICollectionViewCell {
    private let line = StepLineView()
    private let body = MarkdownView()
    private let indented = UIView()
    private var leading: NSLayoutConstraint!
    var onResize: (() -> Void)? {
        get { body.onResize }
        set { body.onResize = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        body.translatesAutoresizingMaskIntoConstraints = false
        indented.addSubview(body)
        let stack = UIStackView(arrangedSubviews: [line, indented])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        leading = stack.leadingAnchor.constraint(equalTo: column.leadingAnchor)
        NSLayoutConstraint.activate([
            leading,
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            stack.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            body.topAnchor.constraint(equalTo: indented.topAnchor),
            body.bottomAnchor.constraint(equalTo: indented.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: indented.leadingAnchor, constant: StepLineView.indent),
            body.trailingAnchor.constraint(equalTo: indented.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// `nested` when the thought shows inside its group.
    func configure(_ item: AgentChatItem, expanded: Bool, nested: Bool) {
        let thought = (item.detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        line.label.text = item.isComplete ? "Thought" : "Thinking"
        line.show(icon: .lightbulb, expanded: thought.isEmpty ? nil : expanded)
        leading.constant = nested ? StepLineView.indent : 0
        indented.isHidden = !expanded || thought.isEmpty
        if expanded, !thought.isEmpty { body.show(thought, textColor: .secondaryLabel, textStyle: .subheadline) }
        accessibilityElements = [line.label, body]
        line.label.accessibilityTraits = .button
        line.label.accessibilityHint = expanded ? "Hides the reasoning" : "Shows the reasoning"
    }
}

/// "Load Earlier Messages" above the oldest message shown, for what a long
/// conversation no longer holds; a spinner while a page loads.
final class EarlierCell: UICollectionViewCell {
    private let button = UIButton(configuration: .plain())

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        button.configuration?.image = AppIcon.history.systemImage
        button.configuration?.imagePadding = 6
        button.configuration?.baseForegroundColor = .secondaryLabel
        button.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
        button.isUserInteractionEnabled = false
        button.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(button)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            button.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            button.centerXAnchor.constraint(equalTo: column.centerXAnchor),
            button.leadingAnchor.constraint(greaterThanOrEqualTo: column.leadingAnchor),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(hidden: Int, loading: Bool) {
        let title = loading ? "Loading Earlier Messages…" : "Load Earlier Messages"
        var text = AttributedString(title)
        text.font = .preferredFont(forTextStyle: .footnote)
        button.configuration?.attributedTitle = text
        button.configuration?.showsActivityIndicator = loading
        accessibilityLabel = title
        accessibilityValue = hidden == 1 ? "1 older message" : "\(hidden) older messages"
    }
}

/// A notice, small and centered; errors as a red card.
final class NoticeCell: UICollectionViewCell {
    private let label = UILabel()
    private let card = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        label.numberOfLines = 0
        label.adjustsFontForContentSizeCategory = true
        card.layer.cornerRadius = 14
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)
        card.addSubview(label)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            card.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            label.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
            label.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ item: AgentChatItem, isError: Bool) {
        let text = [item.text, isError ? item.detail : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        label.text = text
        if isError {
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.textColor = .systemRed
            label.textAlignment = .natural
            card.backgroundColor = UIColor.systemRed.withAlphaComponent(0.1)
        } else {
            label.font = .preferredFont(forTextStyle: .footnote)
            label.textColor = .secondaryLabel
            label.textAlignment = .center
            card.backgroundColor = .clear
        }
    }
}

/// A turn nobody typed, such as a report from an agent this conversation started: a card
/// with what happened as its title and the reply it carries, folded until tapped when long.
final class AutomaticTurnCell: UICollectionViewCell {
    private let icon = UIImageView()
    private let title = UILabel()
    private let details = UILabel()
    private let body = MarkdownView()
    private let more = UILabel()
    private let card = UIView()
    private var bodyCap: NSLayoutConstraint?
    private var border = UIColor.separator
    var onResize: (() -> Void)? {
        get { body.onResize }
        set { body.onResize = newValue }
    }
    /// A reply longer than this folds until the card is tapped.
    static let foldLength = 480

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 10
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 1
        card.translatesAutoresizingMaskIntoConstraints = false
        // One line with a small mark, as the Mac's transcript shows a turn nobody typed.
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        title.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .medium))
        title.adjustsFontForContentSizeCategory = true
        title.numberOfLines = 1
        title.lineBreakMode = .byTruncatingTail
        details.font = .preferredFont(forTextStyle: .caption1)
        details.adjustsFontForContentSizeCategory = true
        details.textColor = .secondaryLabel
        more.font = .preferredFont(forTextStyle: .caption1)
        more.adjustsFontForContentSizeCategory = true
        more.textColor = .secondaryLabel
        body.clipsToBounds = true
        let header = UIStackView(arrangedSubviews: [icon, title])
        header.spacing = 10
        header.alignment = .center
        let stack = UIStackView(arrangedSubviews: [header, details, body, more])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)
        card.addSubview(stack)
        bodyCap = body.heightAnchor.constraint(lessThanOrEqualToConstant: 140)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
            card.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
        ])
        isAccessibilityElement = true
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in self.applyBorder() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ note: AgentAutomaticTurnNote, expanded: Bool) {
        let (glyph, color): (AppIcon, UIColor) = switch note.outcome {
        case .finished: (.circleCheck, .systemGreen)
        case .failed: (.circleAlert, .systemRed)
        case .waiting: (.hand, .systemOrange)
        case .stopped: (.minusCircle, .secondaryLabel)
        case .resumed: (.refresh, .secondaryLabel)
        case .continued: (.sparkles, .secondaryLabel)
        }
        icon.image = glyph.systemImage
        icon.tintColor = color
        title.text = note.title
        details.text = note.details
        details.isHidden = note.details == nil
        let source = note.body.map { note.bodyCutShort ? $0 + "\n\n_Cut short_" : $0 }
        body.isHidden = source == nil
        if let source { body.show(source, textColor: .secondaryLabel, textStyle: .subheadline) }
        let folds = (source?.count ?? 0) > Self.foldLength
        bodyCap?.isActive = folds && !expanded
        more.isHidden = !folds
        more.text = expanded ? "Show less" : "Show more"
        border = note.outcome == .failed ? UIColor.systemRed.withAlphaComponent(0.35)
            : note.outcome == .waiting ? UIColor.systemOrange.withAlphaComponent(0.35) : .separator
        applyBorder()
        accessibilityLabel = note.title
        accessibilityValue = [note.details, note.body].compactMap { $0 }.joined(separator: ". ")
        accessibilityHint = folds ? (expanded ? "Folds the reply" : "Shows the whole reply") : nil
    }

    /// A CGColor border doesn't follow the appearance by itself.
    private func applyBorder() {
        card.layer.borderColor = border.resolvedColor(with: traitCollection).cgColor
    }
}

/// "Worked for 1m 12s" under a prompt, over a hairline: what the agent did on the way to its
/// answer, which opens on a tap.
final class WorkCell: UICollectionViewCell {
    private let label = UILabel()
    private let chevron = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        label.adjustsFontForContentSizeCategory = true
        label.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .medium))
        label.textColor = .secondaryLabel
        chevron.tintColor = .tertiaryLabel
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1, scale: .small)
        let stack = UIStackView(arrangedSubviews: [label, chevron, UIView()])
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        let line = UIView()
        line.backgroundColor = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        contentView.addSubview(line)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            line.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 12),
            line.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale)),
            line.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(duration: TimeInterval?, expanded: Bool) {
        label.text = duration.map { "Worked for \(Self.format($0))" } ?? "Worked"
        chevron.image = UIImage(systemName: expanded ? "chevron.down" : "chevron.right")
        accessibilityLabel = label.text
        accessibilityHint = expanded ? "Hides the work" : "Shows the work"
    }

    static func format(_ duration: TimeInterval) -> String {
        let seconds = Int(duration.rounded())
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \(seconds / 60 % 60)m"
    }
}

/// A copy button and the time under a finished answer.
final class TurnEndCell: UICollectionViewCell {
    private let label = UILabel()
    private let copy = UIButton(type: .system)
    /// Copies the turn's reply.
    var onCopy: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        label.font = .preferredFont(forTextStyle: .caption1)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .tertiaryLabel
        var configuration = UIButton.Configuration.plain()
        configuration.image = AppIcon.copy.systemImage
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .caption1)
        configuration.baseForegroundColor = .tertiaryLabel
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        copy.configuration = configuration
        // The icon stays inside its button at the largest text sizes.
        copy.maximumContentSizeCategory = .extraExtraExtraLarge
        copy.accessibilityLabel = "Copy Reply"
        copy.addAction(UIAction { [weak self] _ in self?.onCopy?() }, for: .primaryActionTriggered)
        let stack = UIStackView(arrangedSubviews: [copy, label])
        stack.spacing = 2
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
            // The icon, not its touch area, lines up with the text.
            stack.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: -8),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: column.trailingAnchor),
            copy.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),
            copy.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(completedAt: Date) {
        label.text = completedAt.formatted(date: Calendar.current.isDateInToday(completedAt) ? .omitted : .abbreviated,
                                           time: .shortened)
        label.accessibilityLabel = label.text.map { "Finished \($0)" }
    }
}

/// "3 files changed  +40 −12" at the end of a turn; it opens the turn's recorded diff.
final class ChangesCell: UICollectionViewCell {
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.lineBreakMode = .byTruncatingMiddle
        let icon = UIImageView(image: UIImage(systemName: "doc.badge.plus"))
        icon.tintColor = .secondaryLabel
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let chevron = UIImageView(image: UIImage(systemName: "chevron.right"))
        chevron.tintColor = .tertiaryLabel
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1, scale: .small)
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        let stack = UIStackView(arrangedSubviews: [icon, label, chevron, UIView()])
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
            stack.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: column.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ checkpoint: AgentTurnCheckpoint, comments: Int) {
        let files = checkpoint.totalFiles == 1 ? "1 file changed" : "\(checkpoint.totalFiles) files changed"
        let text = NSMutableAttributedString(string: files + "  ")
        text.append(NSAttributedString(string: "+\(checkpoint.additions)", attributes: [.foregroundColor: UIColor.systemGreen]))
        text.append(NSAttributedString(string: " −\(checkpoint.deletions)", attributes: [.foregroundColor: UIColor.systemRed]))
        if comments > 0 {
            text.append(NSAttributedString(string: comments == 1 ? "  · 1 comment" : "  · \(comments) comments"))
        }
        label.attributedText = text
        accessibilityLabel = "\(files), \(checkpoint.additions) lines added, \(checkpoint.deletions) removed"
            + (comments > 0 ? ", \(comments) review comments" : "")
        accessibilityTraits = .button
        accessibilityHint = "Shows the changes"
        isAccessibilityElement = true
    }
}

/// The agent is working: an animated glyph and the time it has worked, which
/// stands still while it waits for you.
final class WorkingCell: UICollectionViewCell {
    private let icon = UIImageView(image: UIImage(systemName: "ellipsis"))
    private let label = UILabel()
    private var turn: AgentChatTurn?
    private var timer: Timer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        let column = ReadableColumn.guide(in: contentView)
        icon.tintColor = .secondaryLabel
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body, scale: .large)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .secondaryLabel
        let stack = UIStackView(arrangedSubviews: [icon, label, UIView()])
        stack.spacing = 8
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: column.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(turn: AgentChatTurn?) {
        self.turn = turn
        icon.addSymbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeat(.continuous))
        tick()
        timer?.invalidate()
        timer = nil
        // Paused while waiting for an answer: nothing changes until the next snapshot.
        guard turn != nil, turn?.waitingSince == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        guard let turn else {
            label.text = "Working"
            return
        }
        let state = turn.waitingSince == nil ? "Working for " : "Waiting for you · "
        label.text = state + WorkCell.format(turn.workingTime(at: Date()))
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        timer?.invalidate()
        timer = nil
        icon.removeAllSymbolEffects()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            timer?.invalidate()
            timer = nil
        }
    }
}
