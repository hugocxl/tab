import AppKit

/// Annotate's controls, floating over the bottom of the page: the tool, the
/// notes waiting to be sent, and what to do with them.
final class BrowserAnnotatePanel: ThemedView {
    struct Row: Equatable {
        var id: String
        var number: Int
        var label: String
        var note: String
    }

    let tools = SegmentedPill(["Annotate", "Grab", "Draw"], selected: 0)
    let close = IconButton(.close, label: "Close")
    let details = NSButton(checkboxWithTitle: "Include page details", target: nil, action: nil)
    let clear = NSButton(title: "Clear", target: nil, action: nil)
    let copyNotes = NSButton(title: "Copy", target: nil, action: nil)
    let send = NSButton(title: "Send to…", target: nil, action: nil)
    let drawTools = SegmentedPill(BrowserDrawing.Tool.allCases.map(\.title), selected: 0)
    let ink = PopUpInk()
    let undo = IconButton(.reset, label: "Undo (⌘Z)")
    let copyDrawing = NSButton(title: "Copy", target: nil, action: nil)
    let addDrawing = NSButton(title: "Add to Notes", target: nil, action: nil)
    var onEdit: ((String, NSView) -> Void)?
    var onRemove: ((String) -> Void)?

    private let hint = makeLabel("", font: AppFont.footnote)
    private let list = NSStackView()
    private let scroll = ScrollView()
    private var listHeight: NSLayoutConstraint?
    private let drawRow = NSStackView()
    private let sendRow = NSStackView()
    private var rows: [Row] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        for (index, tip) in ["Add a note to an element (A)", "Copy an element’s HTML and text (G)", "Draw on a picture of the page (D)"].enumerated() {
            tools.setToolTip(tip, forSegment: index)
        }
        tools.setAccessibilityLabel("Annotate tool")
        drawTools.setAccessibilityLabel("Drawing tool")
        details.toolTip = "Adds the DOM path, HTML, styles, size and nearby elements"
        for button in [clear, copyNotes, send, copyDrawing, addDrawing] { button.controlSize = .regular }
        hint.lineBreakMode = .byTruncatingTail
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hint.setContentHuggingPriority(.defaultLow, for: .horizontal)

        for pill in [tools, drawTools] { pill.setContentHuggingPriority(.required, for: .horizontal) }

        let top = NSStackView(views: [tools, hint, close])
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        list.translatesAutoresizingMaskIntoConstraints = false
        scroll.content.addSubview(list)
        list.pinEdges(to: scroll.content)
        for view in [drawTools, ink, undo, NSView(), copyDrawing, addDrawing] { drawRow.addArrangedSubview(view) }
        for view in [details, NSView(), clear, copyNotes, send] { sendRow.addArrangedSubview(view) }
        for row in [top, drawRow, sendRow] {
            row.orientation = .horizontal
            row.distribution = .fill
            row.alignment = .centerY
            row.spacing = 6
        }
        let column = NSStackView(views: [top, drawRow, scroll, sendRow])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        for row in column.arrangedSubviews { row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        let height = scroll.heightAnchor.constraint(equalToConstant: 0)
        listHeight = height
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            column.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            height,
        ])
        shadow = NSShadow()
        layer?.shadowOpacity = 0.25
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: 3)
        layer?.cornerRadius = Metrics.cardRadius
        layer?.borderWidth = Metrics.border
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var mouseDownCanMoveWindow: Bool { false }
    /// Clicks between controls stay off the page beneath.
    override func mouseDown(with event: NSEvent) {}

    override func themeDidChange() {
        layer?.backgroundColor = theme.raised.withAlphaComponent(1).cgColor
        layer?.borderColor = theme.cardBorder.cgColor
        hint.textColor = theme.fgMuted
        rebuild()
    }

    func update(tool: BrowserAnnotator.Tool?, rows: [Row], canDraw: Bool, sending: Bool) {
        tools.selectedSegment = tool?.rawValue ?? -1
        drawRow.isHidden = tool != .draw
        sendRow.isHidden = rows.isEmpty
        scroll.isHidden = rows.isEmpty
        addDrawing.isEnabled = canDraw
        copyDrawing.isEnabled = canDraw
        undo.isEnabled = canDraw
        for button in [clear, copyNotes, send] { button.isEnabled = !sending }
        send.title = sending ? "Sending…" : "Send to…"
        switch tool {
        case .annotate: hint.stringValue = rows.isEmpty ? "Click an element to add a note" : ""
        case .grab: hint.stringValue = "Click an element to copy it"
        case .draw, nil: hint.stringValue = ""
        }
        if rows != self.rows {
            self.rows = rows
            rebuild()
        }
    }

    private func rebuild() {
        for view in list.arrangedSubviews { view.removeFromSuperview() }
        for row in rows {
            let view = BrowserNoteRow(row, theme: theme)
            view.onEdit = { [weak self, weak view] in
                guard let view else { return }
                self?.onEdit?(row.id, view)
            }
            view.onRemove = { [weak self] in self?.onRemove?(row.id) }
            list.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        listHeight?.constant = min(CGFloat(rows.count) * (BrowserNoteRow.height + list.spacing), 4.5 * BrowserNoteRow.height)
    }
}

/// The ink's color, as a menu of swatches.
final class PopUpInk: NSPopUpButton {
    var onChange: ((BrowserDrawing.Ink) -> Void)?

    init() {
        super.init(frame: .zero, pullsDown: false)
        translatesAutoresizingMaskIntoConstraints = false
        for ink in BrowserDrawing.Ink.allCases {
            let item = NSMenuItem(title: ink.title, action: nil, keyEquivalent: "")
            item.image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
                let dot = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
                ink.color.setFill()
                dot.fill()
                NSColor.gray.withAlphaComponent(0.5).setStroke()
                dot.stroke()
                return true
            }
            menu?.addItem(item)
        }
        selectItem(at: 0)
        imagePosition = .imageOnly
        target = self
        action = #selector(changed)
        setAccessibilityLabel("Drawing color")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func changed() {
        BrowserDrawing.Ink(rawValue: indexOfSelectedItem).map { onChange?($0) }
    }
}

/// One waiting note: its marker's number, what it is on and what it says. A
/// click edits it.
final class BrowserNoteRow: HoverView {
    static let height: CGFloat = 26
    var onEdit: (() -> Void)?
    var onRemove: (() -> Void)?

    init(_ row: BrowserAnnotatePanel.Row, theme: AppTheme) {
        super.init(frame: .zero)
        self.theme = theme
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = Metrics.radiusMedium
        let number = makeLabel("\(row.number)", font: AppFont.digits(11, weight: .semibold))
        number.textColor = theme.accent
        number.setContentHuggingPriority(.required, for: .horizontal)
        let text = makeLabel("", font: AppFont.small)
        let content = NSMutableAttributedString(string: row.note.isEmpty ? "Add a note…" : row.note.replacingOccurrences(of: "\n", with: " "), attributes: [
            .font: AppFont.small, .foregroundColor: row.note.isEmpty ? theme.fgDim : theme.fg,
        ])
        content.append(NSAttributedString(string: "  \(row.label)", attributes: [.font: AppFont.footnote, .foregroundColor: theme.fgMuted]))
        text.attributedStringValue = content
        text.lineBreakMode = .byTruncatingTail
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let remove = IconButton(.close, label: "Remove Note \(row.number)", side: 20) { [weak self] in self?.onRemove?() }
        let line = NSStackView(views: [number, text, remove])
        line.distribution = .fill
        line.spacing = 8
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            line.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Note \(row.number) on \(row.label): \(row.note)")
        toolTip = row.note.isEmpty ? nil : row.note
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onEdit?() }
    }
    override func accessibilityPerformPress() -> Bool { onEdit?(); return true }
    override func hoverDidChange() { layer?.backgroundColor = isHovered ? theme.hover.cgColor : nil }
}
