import AppKit

/// Writes or edits one note, in a popover on its element. Return saves,
/// Shift-Return starts a line and Escape cancels.
final class BrowserNoteEditor: NSViewController, NSTextViewDelegate {
    private let label: String
    private let initial: String
    private let isNew: Bool
    private let theme: AppTheme
    private let onSave: (String) -> Void
    private let onCancel: () -> Void
    let input = NSTextView()
    private var save: NSButton?

    init(label: String, text: String, isNew: Bool, theme: AppTheme, onSave: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.label = label
        initial = text
        self.isNew = isNew
        self.theme = theme
        self.onSave = onSave
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var text: String { input.string.trimmingCharacters(in: .whitespacesAndNewlines) }

    override func loadView() {
        let title = makeLabel(label, font: AppFont.footnoteMedium)
        title.textColor = theme.fgMuted
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        input.string = initial
        input.delegate = self
        input.font = AppFont.body
        input.textColor = theme.fg
        input.insertionPointColor = theme.fg
        input.drawsBackground = false
        input.isRichText = false
        input.allowsUndo = true
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.textContainerInset = NSSize(width: 2, height: 4)
        input.autoresizingMask = [.width]
        input.isVerticallyResizable = true
        input.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        input.setAccessibilityLabel("Note for the agent")
        let scroll = NSScrollView()
        scroll.documentView = input
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = Metrics.radiusMedium
        scroll.layer?.backgroundColor = theme.hover.cgColor
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelNote))
        let save = NSButton(title: isNew ? "Add Note" : "Save", target: self, action: #selector(saveNote))
        save.bezelColor = theme.accent
        self.save = save
        let buttons = NSStackView(views: [NSView(), cancel, save])
        buttons.spacing = Metrics.controlGap
        let column = NSStackView(views: [title, scroll, buttons])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 6
        column.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        column.frame = NSRect(x: 0, y: 0, width: 300, height: 150)
        for row in [title, scroll, buttons] {
            row.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -24).isActive = true
        }
        view = column
        preferredContentSize = column.frame.size
        updateSave()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(input)
        input.setSelectedRange(NSRange(location: (input.string as NSString).length, length: 0))
    }

    private func updateSave() { save?.isEnabled = !text.isEmpty }

    func textDidChange(_ notification: Notification) { updateSave() }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { return false }
            saveNote()
            return true
        case #selector(cancelOperation(_:)):
            cancelNote()
            return true
        default: return false
        }
    }

    @objc func saveNote() {
        guard !text.isEmpty else { return }
        onSave(text)
    }

    @objc private func cancelNote() { onCancel() }
}
