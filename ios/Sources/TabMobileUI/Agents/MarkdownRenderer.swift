import TabCommon
import TabMobileKit
import UIKit

/// Renders Markdown text into attributed text for a `UITextView`: headings,
/// paragraphs, lists with task checkboxes, emphasis, inline code,
/// strikethrough, links and images as links, sized with Dynamic Type. Code
/// blocks, tables, quotes and rules are split off first by `MarkdownBlock`
/// and drawn by `MarkdownView`; the renderer still draws them plainly when
/// given them.
enum MarkdownRenderer {
    static func render(_ markdown: String, textColor: UIColor = .label,
                       textStyle: UIFont.TextStyle = .body) -> NSAttributedString {
        let base = UIFont.preferredFont(forTextStyle: textStyle)
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else {
            return NSAttributedString(string: markdown, attributes: [.font: base, .foregroundColor: textColor])
        }
        let output = NSMutableAttributedString()
        var gaps: [(location: Int, height: CGFloat)] = []
        var previousBlock: Int?
        var previousComponents: [PresentationIntent.IntentType] = []
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            let block = components.first?.identity
            let isCode = components.contains { if case .codeBlock = $0.kind { return true } else { return false } }
            if let previousBlock, block != previousBlock {
                output.append(NSAttributedString(string: "\n", attributes: [.font: base]))
                gaps.append((output.length, gap(after: previousComponents, before: components, base: base)))
            }
            var text = String(parsed[run.range].characters)
            if block != previousBlock, let prefix = listPrefix(components) {
                let style = paragraph(components, base: base)
                if let task = taskMarker(text) {
                    // "- [x] Done" draws a checkbox in place of the bullet.
                    text.removeFirst(task.length)
                    output.append(checkbox(task.checked, font: base, color: textColor, paragraph: style))
                    output.append(NSAttributedString(string: "\t", attributes: [.font: base, .paragraphStyle: style]))
                } else {
                    output.append(NSAttributedString(string: prefix, attributes: [
                        .font: base, .foregroundColor: UIColor.secondaryLabel, .paragraphStyle: style,
                    ]))
                }
            }
            previousBlock = block
            previousComponents = components

            if isCode, text.hasSuffix("\n") { text.removeLast() }
            output.append(NSAttributedString(string: text, attributes: attributes(run, components: components,
                                                                                  textColor: textColor, base: base,
                                                                                  textStyle: textStyle)))
        }
        for gap in gaps where gap.location < output.length {
            space(output, paragraphAt: gap.location, before: gap.height)
        }
        chipThreadLinks(output, font: base)
        InlineCodePill.addRoom(to: output)
        return output
    }

    /// Links to other conversations read as the conversation icon and its title,
    /// still linked, so tapping one opens the conversation.
    static func chipThreadLinks(_ text: NSMutableAttributedString, font: UIFont) {
        var links: [(NSRange, AgentThreadLink)] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
            if let url, let link = AgentThreadLink(url) { links.append((range, link)) }
        }
        for (range, link) in links.reversed() {
            let label = (text.string as NSString).substring(with: range)
            var attributes = text.attributes(at: range.location, effectiveRange: nil)
            attributes[.foregroundColor] = UIColor.tintColor
            let chip = NSMutableAttributedString()
            let configuration = UIImage.SymbolConfiguration(font: font, scale: .small)
            if let icon = UIImage(systemName: AppIcon.conversation.symbolName, withConfiguration: configuration)?
                .withTintColor(.tintColor, renderingMode: .alwaysOriginal) {
                chip.append(NSAttributedString(attachment: NSTextAttachment(image: icon)))
                chip.append(NSAttributedString(string: "\u{2009}"))
            }
            chip.append(NSAttributedString(string: link.chipTitle(label: label)))
            chip.addAttributes(attributes, range: NSRange(location: 0, length: chip.length))
            text.replaceCharacters(in: range, with: chip)
        }
    }

    /// The space above a block, in step with the desktop's: more above
    /// headings, less between the items of one list, and none inside a block.
    private static func gap(after previous: [PresentationIntent.IntentType],
                            before next: [PresentationIntent.IntentType], base: UIFont) -> CGFloat {
        let size = base.pointSize
        if next.contains(where: { if case .header = $0.kind { return true } else { return false } }) {
            return (size * 1.4).rounded()
        }
        if let list = outermostList(next), list == outermostList(previous) {
            return (size * 0.3).rounded()
        }
        return (size * 0.75).rounded()
    }

    private static func outermostList(_ components: [PresentationIntent.IntentType]) -> Int? {
        components.last {
            switch $0.kind {
            case .orderedList, .unorderedList: true
            default: false
            }
        }?.identity
    }

    /// Sets the space above the paragraph at `location` only, so the lines
    /// of a code block stay together.
    private static func space(_ text: NSMutableAttributedString, paragraphAt location: Int, before height: CGFloat) {
        let range = (text.string as NSString).paragraphRange(for: NSRange(location: location, length: 0))
        text.enumerateAttribute(.paragraphStyle, in: range) { value, subrange, _ in
            guard let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle else { return }
            style.paragraphSpacingBefore = height
            text.addAttribute(.paragraphStyle, value: style, range: subrange)
        }
    }

    /// The extra space between a message's lines, for easy reading at any text size.
    static func lineSpacing(_ font: UIFont) -> CGFloat { (font.pointSize * 0.2).rounded() }

    /// Code at `scale` of the text style's size, which grows and shrinks with Dynamic Type
    /// as the text around it does.
    static func monospacedFont(for textStyle: UIFont.TextStyle, scale: CGFloat = 0.9) -> UIFont {
        let standard = UIFont.preferredFont(forTextStyle: textStyle,
                                            compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
        let font = UIFont.monospacedSystemFont(ofSize: (standard.pointSize * scale).rounded(), weight: .regular)
        return UIFontMetrics(forTextStyle: textStyle).scaledFont(for: font)
    }

    private static func attributes(_ run: AttributedString.Runs.Run, components: [PresentationIntent.IntentType],
                                   textColor: UIColor, base: UIFont,
                                   textStyle: UIFont.TextStyle) -> [NSAttributedString.Key: Any] {
        var font = base
        var color = textColor
        var attributes: [NSAttributedString.Key: Any] = [:]
        for component in components {
            switch component.kind {
            case .header(let level):
                if textStyle == .body {
                    let style: UIFont.TextStyle = switch level {
                    case 1: .title2
                    case 2: .title3
                    case 3: .headline
                    default: .subheadline
                    }
                    font = UIFont.preferredFont(forTextStyle: style).withTraits(.traitBold)
                } else {
                    font = base.withTraits(.traitBold)
                }
            case .codeBlock:
                font = monospacedFont(for: textStyle)
                attributes[.backgroundColor] = UIColor.secondarySystemFill
            case .blockQuote:
                color = .secondaryLabel
            default:
                break
            }
        }
        if let inline = run.inlinePresentationIntent {
            if inline.contains(.code) {
                // A rounded pill the text view draws, as the Mac's transcript shows inline code.
                font = monospacedFont(for: textStyle, scale: 0.85)
                attributes[.tabInlineCode] = true
            }
            if inline.contains(.stronglyEmphasized) { font = font.withTraits(.traitBold) }
            if inline.contains(.emphasized) { font = font.withTraits(.traitItalic) }
            if inline.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        }
        // Only web, mail and conversation links are tappable; any other scheme stays plain text.
        if let link = run.link ?? run.imageURL, LinkPolicy.isTranscriptLink(link) { attributes[.link] = link }
        attributes[.font] = font
        attributes[.foregroundColor] = color
        attributes[.paragraphStyle] = paragraph(components, base: base)
        return attributes
    }

    /// `[ ] ` or `[x] ` opening a list item.
    private static func taskMarker(_ text: String) -> (checked: Bool, length: Int)? {
        let head = text.prefix(4)
        guard head.count == 4, head.hasPrefix("["), head.dropFirst(2).hasPrefix("] ") else { return nil }
        switch head.dropFirst().first {
        case " ": return (false, 4)
        case "x", "X": return (true, 4)
        default: return nil
        }
    }

    private static func checkbox(_ checked: Bool, font: UIFont, color: UIColor,
                                 paragraph: NSParagraphStyle) -> NSAttributedString {
        let configuration = UIImage.SymbolConfiguration(font: font, scale: .small)
        let symbol = UIImage(systemName: checked ? "checkmark.square.fill" : "square", withConfiguration: configuration)?
            .withTintColor(checked ? .tintColor : .secondaryLabel, renderingMode: .alwaysOriginal)
        guard let symbol else { return NSAttributedString(string: checked ? "☑" : "☐", attributes: [.font: font]) }
        let text = NSMutableAttributedString(attachment: NSTextAttachment(image: symbol))
        text.addAttributes([.font: font, .foregroundColor: color, .paragraphStyle: paragraph],
                           range: NSRange(location: 0, length: text.length))
        return text
    }

    /// "• " or "3. " at the start of a list item, nested lists indented.
    private static func listPrefix(_ components: [PresentationIntent.IntentType]) -> String? {
        guard let itemIndex = components.firstIndex(where: {
            if case .listItem = $0.kind { return true } else { return false }
        }), case .listItem(let ordinal) = components[itemIndex].kind else { return nil }
        // Only the item's first paragraph gets the marker.
        guard components.prefix(itemIndex).allSatisfy({ if case .paragraph = $0.kind { return true } else { return false } }) else {
            return nil
        }
        let ordered = components.dropFirst(itemIndex + 1).first.map {
            if case .orderedList = $0.kind { return true } else { return false }
        } ?? false
        let depth = components.filter {
            if case .unorderedList = $0.kind { return true } else { return false }
        }.count
        return ordered ? "\(ordinal).\t" : (depth > 1 ? "◦\t" : "•\t")
    }

    private static func paragraph(_ components: [PresentationIntent.IntentType], base: UIFont) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        let depth = components.filter {
            switch $0.kind {
            case .orderedList, .unorderedList: true
            default: false
            }
        }.count
        let quote = components.contains { if case .blockQuote = $0.kind { return true } else { return false } }
        let indent = CGFloat(max(0, depth - 1)) * 22 + (quote ? 14 : 0)
        // The marker sits at the indent; text, wrapped lines too, starts at the tab stop.
        let text = indent + (depth > 0 ? 22 : 0)
        style.firstLineHeadIndent = indent
        style.headIndent = text
        style.tabStops = [NSTextTab(textAlignment: .natural, location: text)]
        style.defaultTabInterval = 22
        style.lineSpacing = lineSpacing(base)
        return style
    }
}

extension UIFont {
    func withTraits(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        guard let descriptor = fontDescriptor.withSymbolicTraits(fontDescriptor.symbolicTraits.union(traits)) else {
            return self
        }
        return UIFont(descriptor: descriptor, size: 0)
    }
}

extension NSAttributedString.Key {
    /// Inline code, drawn on a rounded pill by `TranscriptTextView`.
    static let tabInlineCode = NSAttributedString.Key("TabInlineCode")
}

/// Inline code's pill: its padding beside the text and its fill.
enum InlineCodePill {
    static let padding: CGFloat = 4
    /// The space between a pill and the text beside it.
    static let gap: CGFloat = 2
    static let radius: CGFloat = 5
    static var fill: UIColor { UIColor.label.withAlphaComponent(0.1) }

    /// Leaves room for each pill's padding and a small gap: kerning after the character
    /// before it and after its own last character.
    static func addRoom(to text: NSMutableAttributedString) {
        let whole = NSRange(location: 0, length: text.length)
        text.enumerateAttribute(.tabInlineCode, in: whole) { value, range, _ in
            guard value != nil, range.length > 0 else { return }
            if range.location > 0 { text.addAttribute(.kern, value: padding + gap, range: NSRange(location: range.location - 1, length: 1)) }
            text.addAttribute(.kern, value: padding + gap, range: NSRange(location: NSMaxRange(range) - 1, length: 1))
        }
    }
}
