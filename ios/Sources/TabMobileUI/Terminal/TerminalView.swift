import TabCommon
import TabConnection
import TabMobileKit
import TabProtocol
import UIKit

/// Shows a terminal session and types into it.
///
/// Rows are separate layers that redraw only when their content changes, the
/// cursor is a layer of its own that blinks on the render server, and frames
/// are acknowledged in the layout pass that draws them, so the server never
/// sends faster than this view shows.
final class TerminalView: UIView, UIKeyInput, TerminalDisplay {
    let controller: TerminalController
    private(set) var font: TerminalFont
    private(set) var palette: TerminalPalette
    private var rowLayers: [TerminalRowLayer] = []
    private let cursorLayer = TerminalCursorLayer()
    private let padding = UIEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
    private var gridSize = Size(cols: 0, rows: 0)
    private var dirty = GridChanges()
    private var frameWaiting = false
    private var keys: (any TerminalKeysDisplay)?
    private var editMenu: UIEditMenuInteraction?

    /// Which on-screen keys sit above the system keyboard.
    var keyboardLayout: Preferences.KeyboardLayout = .compact {
        didSet {
            guard keyboardLayout != oldValue else { return }
            keys = nil
            reloadInputViews()
        }
    }

    /// Modifiers tapped on the on-screen keys, for the next key or until unlocked.
    private var latch = TerminalKeyLatch() {
        didSet { if latch != oldValue { keys?.show(latch) } }
    }

    // Scrolling and selection.
    private var scrollRemainder: CGFloat = 0
    private var momentum: CADisplayLink?
    private var momentumVelocity: CGFloat = 0
    private var selection: TerminalSelection?
    private let startHandle = TerminalSelectionHandle(end: .start)
    private let endHandle = TerminalSelectionHandle(end: .end)
    /// Whether the selection shows its handles: not while a long press still extends it.
    private var handlesWanted = false
    /// The selection's other end while a handle is dragged, and where the
    /// finger holds the handle relative to the edge it marks.
    private var handleDrag: (fixed: TerminalPoint, offset: CGPoint)?
    private var pinchStart: CGFloat = 0

    /// Search matches to highlight, and which one is shown.
    var search: TerminalSearch? {
        didSet { if search != oldValue { redrawSelection() } }
    }

    /// Called when the grid's font size changes by pinching.
    var onFontSizeChange: ((CGFloat) -> Void)?
    /// Called to open the find bar, from the edit menu or Command-F.
    var onFind: (() -> Void)?

    init(controller: TerminalController, fontSize: CGFloat, scheme: ColorScheme, dark: Bool) {
        self.controller = controller
        let scale = UITraitCollection.current.displayScale > 0 ? UITraitCollection.current.displayScale : 3
        font = TerminalFont(size: fontSize, scale: scale)
        palette = TerminalPalette(scheme: scheme, dark: dark)
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = palette.uiColor(palette.background)
        layer.addSublayer(cursorLayer)
        cursorLayer.zPosition = 1
        installGestures()
        for handle in [startHandle, endHandle] {
            handle.isHidden = true
            handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(handleDragged)))
            addSubview(handle)
        }
        controller.display = self
        controller.onClipboardWrite = { text in
            MainActor.assumeIsolated {
                _ = TerminalClipboard.write(text, allowed: Preferences.shared.terminalClipboardWrite, to: .general)
            }
        }
        isAccessibilityElement = true
        accessibilityLabel = "Terminal"
        accessibilityHint = "Double-tap to type. Read line by line with the rotor."
        accessibilityCustomActions = accessibilityActions()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Appearance

    func apply(fontSize: CGFloat, scheme: ColorScheme, dark: Bool) {
        let scale = traitCollection.displayScale
        if fontSize != font.size || scale != font.scale { font = TerminalFont(size: fontSize, scale: scale) }
        palette = TerminalPalette(scheme: scheme, dark: dark)
        backgroundColor = palette.uiColor(palette.background)
        for row in rowLayers {
            row.runs = []
            row.setNeedsDisplay()
        }
        setNeedsLayout()
    }

    var terminalColors: TerminalColors { palette.terminalColors }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let usable = bounds.inset(by: padding)
        let size = Size(cols: UInt16(clamping: max(2, Int(usable.width / font.cellWidth))),
                        rows: UInt16(clamping: max(2, Int(usable.height / font.cellHeight))))
        if size != gridSize || rowLayers.first?.bounds.width != usable.width {
            gridSize = size
            layoutRows(width: usable.width)
            let cell = CellSize(width: UInt16(font.cellWidth * font.scale), height: UInt16(font.cellHeight * font.scale))
            if window != nil { controller.attach(size: size, cell: cell) }
            dirty = GridChanges(full: true, cursor: true)
        }
        flushChanges()
        if frameWaiting {
            frameWaiting = false
            controller.frameDrawn()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            controller.detach()
            stopMomentum()
        } else {
            gridSize = Size(cols: 0, rows: 0)
            setNeedsLayout()
        }
    }

    private func layoutRows(width: CGFloat) {
        let count = Int(gridSize.rows)
        while rowLayers.count < count {
            let row = TerminalRowLayer()
            layer.insertSublayer(row, below: cursorLayer)
            rowLayers.append(row)
        }
        while rowLayers.count > count { rowLayers.removeLast().removeFromSuperlayer() }
        let painter = TerminalRowPainter(font: font, palette: palette)
        for (index, row) in rowLayers.enumerated() {
            row.contentsScale = font.scale
            row.painter = painter
            row.frame = CGRect(x: padding.left, y: padding.top + CGFloat(index) * font.cellHeight,
                               width: width, height: font.cellHeight)
            row.runs = []
            row.setNeedsDisplay()
        }
        cursorLayer.painter = painter
        cursorLayer.contentsScale = font.scale
    }

    // MARK: Drawing

    func gridChanged(_ changes: GridChanges) -> Bool {
        dirty.full = dirty.full || changes.full
        dirty.rows.formUnion(changes.rows)
        dirty.cursor = dirty.cursor || changes.cursor
        guard window != nil else { return false }
        frameWaiting = true
        setNeedsLayout()
        return true
    }

    /// Hands rows that changed to their layers; unchanged rows stay drawn.
    private func flushChanges() {
        guard let grid = controller.grid else { return }
        let changes = dirty
        dirty = GridChanges()
        let rows = changes.full ? IndexSet(integersIn: 0..<rowLayers.count) : changes.rows
        let historyAbove = grid.history.count - grid.scrollOffset
        for index in rows where index < rowLayers.count {
            let content = historyAbove + index
            let links = grid.scrollOffset == 0 ? grid.links.row(UInt16(index), size: grid.size) : []
            let marks = search?.marks(in: grid, contentRow: content).map { TerminalMark(columns: $0.columns, current: $0.current) }
            rowLayers[index].update(grid.contentRow(content) ?? [], selection: selection?.columns(row: content),
                                    marks: marks ?? [], links: links)
        }
        if changes.cursor || changes.full { placeCursor(grid) }
        if changes.full { placeHandles() }
    }

    private func placeCursor(_ grid: RunGrid) {
        let cursor = grid.cursor
        let row = Int(cursor.row) + grid.scrollOffset
        let hidden = !cursor.visible || row >= rowLayers.count || controller.state != .attached
        cursorLayer.isHidden = hidden
        guard !hidden else { return }
        let runs = grid.rows.indices.contains(Int(cursor.row)) ? grid.rows[Int(cursor.row)] : []
        let covered = Self.run(in: runs, at: Int(cursor.col))
        let width = CGFloat(covered.map { TerminalRowPainter.columns($0) } ?? 1) * font.cellWidth
        cursorLayer.frame = CGRect(x: padding.left + CGFloat(cursor.col) * font.cellWidth,
                                   y: padding.top + CGFloat(row) * font.cellHeight, width: width, height: font.cellHeight)
        cursorLayer.shape = cursor.shape
        cursorLayer.focused = isFirstResponder
        cursorLayer.glyph = covered
        cursorLayer.setNeedsDisplay()
        cursorLayer.setBlinking(isFirstResponder && controller.cursorBlinks)
    }

    /// The run covering `column`, as a one-cell run for ASCII.
    private static func run(in runs: [Run], at column: Int) -> Run? {
        var start = 0
        for run in runs {
            let span = TerminalRowPainter.columns(run)
            if column < start + span {
                guard TerminalRowPainter.isSimple(run) else { return run }
                let offset = column - start
                let index = run.text.utf8.index(run.text.utf8.startIndex, offsetBy: offset)
                let byte = run.text.utf8[index]
                return Run(text: String(UnicodeScalar(byte)), width: 1, style: run.style)
            }
            start += span
        }
        return nil
    }

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { true }

    override var inputAccessoryView: UIView? {
        if let keys { return keys }
        let made: any TerminalKeysDisplay = switch keyboardLayout {
        case .full: TerminalKeyboard(terminal: self)
        case .compact: TerminalAccessoryBar(terminal: self)
        }
        made.show(latch)
        keys = made
        return made
    }

    /// Latches or locks a modifier for the keys that follow.
    func tap(_ modifier: KeyModifiers) {
        latch.tap(modifier)
    }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { focusChanged() }
        return became
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { focusChanged() }
        return resigned
    }

    private func focusChanged() {
        if controller.inputModes.focusEvents { controller.send(.focus(isFirstResponder)) }
        dirty.cursor = true
        setNeedsLayout()
    }

    var hasText: Bool { true }

    func insertText(_ text: String) {
        typed()
        var modifiers = latch.consume()
        var text = text
        if modifiers.contains(.shift) {
            modifiers.remove(.shift)
            text = text.uppercased()
        }
        if !modifiers.isEmpty, let event = TerminalKeys.event(for: text, modifiers: modifiers) {
            controller.send(.key(event))
            return
        }
        if text == "\n" {
            controller.send(.key(KeyEvent(key: "enter")))
        } else if text == "\t" {
            controller.send(.key(KeyEvent(key: "tab")))
        } else {
            controller.send(.text(text))
        }
    }

    func deleteBackward() {
        typed()
        sendKey("backspace")
    }

    /// Sends a named key, with any latched modifiers.
    func sendKey(_ name: String, modifiers: KeyModifiers = []) {
        typed()
        let all = modifiers.union(latch.consume())
        controller.send(.key(KeyEvent(key: name, modifiers: all, optionAsAlt: all.contains(.alt))))
    }

    /// Control-C, encoded as the key it is so programs that read keys see it too.
    func sendInterrupt() {
        typed()
        _ = latch.consume()
        guard let event = TerminalKeys.event(for: "c", modifiers: .control) else { return }
        controller.send(.key(event))
    }

    func paste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        typed()
        controller.paste(text)
    }

    private func typed() {
        clearSelection()
        cursorLayer.setBlinking(controller.cursorBlinks)
    }

    // Hardware keyboards: keys go out as key events, so Control, Option,
    // arrows and function keys reach programs exactly as on the Mac.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled: Set<UIPress> = []
        for press in presses {
            guard let key = press.key, let keyEvent = TerminalKeys.event(for: key) else {
                unhandled.insert(press)
                continue
            }
            typed()
            controller.send(.key(keyEvent))
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled: Set<UIPress> = []
        for press in presses {
            guard let key = press.key, let keyEvent = TerminalKeys.event(for: key, action: .release) else {
                unhandled.insert(press)
                continue
            }
            controller.send(.key(keyEvent))
        }
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(title: "Paste", action: #selector(pasteCommand), input: "v", modifierFlags: .command),
            UIKeyCommand(title: "Copy", action: #selector(copyCommand), input: "c", modifierFlags: .command),
            UIKeyCommand(title: "Select All", action: #selector(selectAllCommand), input: "a", modifierFlags: .command),
            UIKeyCommand(title: "Find", action: #selector(findCommand), input: "f", modifierFlags: .command),
            UIKeyCommand(title: "Clear", action: #selector(clearCommand), input: "k", modifierFlags: .command),
            UIKeyCommand(title: "Bigger Text", action: #selector(biggerText), input: "+", modifierFlags: .command),
            UIKeyCommand(title: "Smaller Text", action: #selector(smallerText), input: "-", modifierFlags: .command),
        ]
    }

    @objc private func pasteCommand() { paste() }
    @objc private func copyCommand() { copySelection() }
    @objc private func selectAllCommand() { selectAllContent() }
    @objc private func findCommand() { onFind?() }
    @objc private func clearCommand() { controller.clear() }
    @objc private func biggerText() { onFontSizeChange?(min(28, font.size + 1)) }
    @objc private func smallerText() { onFontSizeChange?(max(8, font.size - 1)) }

    // Text input traits: a terminal wants exactly what was typed.
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var returnKeyType: UIReturnKeyType = .default
    var keyboardAppearance: UIKeyboardAppearance = .default
    var textContentType: UITextContentType! = nil

    // MARK: Gestures

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        addGestureRecognizer(tap)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.maximumNumberOfTouches = 1
        pan.allowedScrollTypesMask = .continuous
        addGestureRecognizer(pan)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        addGestureRecognizer(pinch)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(longPressed))
        press.minimumPressDuration = 0.35
        addGestureRecognizer(press)
        let menu = UIEditMenuInteraction(delegate: self)
        addInteraction(menu)
        editMenu = menu
    }

    /// A touch on a selection handle drags the handle, never the terminal underneath.
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture.view === self, !(gesture is UIPinchGestureRecognizer) {
            let location = gesture.location(in: self)
            if [startHandle, endHandle].contains(where: { !$0.isHidden && $0.frame.contains(location) }) { return false }
        }
        return super.gestureRecognizerShouldBegin(gesture)
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        stopMomentum()
        let point = gesture.location(in: self)
        if selection != nil {
            clearSelection()
            return
        }
        if let url = link(at: point) {
            confirmOpening(url)
            return
        }
        if !isFirstResponder { becomeFirstResponder() }
        guard controller.inputModes.mouseTracking, let cell = cell(at: point) else { return }
        controller.send(.mouse(MouseEvent(action: .press, button: .left, col: cell.col, row: cell.row)))
        controller.send(.mouse(MouseEvent(action: .release, button: .left, col: cell.col, row: cell.row)))
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            stopMomentum()
            scrollRemainder = 0
        case .changed:
            scrollBy(points: gesture.translation(in: self).y, at: gesture.location(in: self))
            gesture.setTranslation(.zero, in: self)
        case .ended:
            startMomentum(gesture.velocity(in: self).y)
        default:
            break
        }
    }

    /// Positive points move content down, showing older lines.
    private func scrollBy(points: CGFloat, at location: CGPoint) {
        scrollRemainder += points
        let rows = Int(scrollRemainder / font.cellHeight)
        guard rows != 0 else { return }
        scrollRemainder -= CGFloat(rows) * font.cellHeight
        let modes = controller.inputModes
        if modes.mouseTracking || (modes.alternateScroll && controller.grid?.historyTotal == 0) {
            let cell = cell(at: location) ?? (0, 0)
            for _ in 0..<min(abs(rows), 100) {
                controller.send(.mouse(MouseEvent(action: .scroll, scroll: rows > 0 ? .up : .down,
                                                  col: cell.col, row: cell.row)))
            }
        } else {
            controller.scroll(by: rows)
        }
    }

    private func startMomentum(_ velocity: CGFloat) {
        guard abs(velocity) > 300 else { return }
        momentumVelocity = velocity
        let link = CADisplayLink(target: self, selector: #selector(stepMomentum))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        momentum = link
    }

    @objc private func stepMomentum(_ link: CADisplayLink) {
        let elapsed = link.targetTimestamp - link.timestamp
        scrollBy(points: momentumVelocity * elapsed, at: CGPoint(x: bounds.midX, y: bounds.midY))
        momentumVelocity *= pow(0.998, elapsed * 1000)
        if abs(momentumVelocity) < 40 { stopMomentum() }
    }

    private func stopMomentum() {
        momentum?.invalidate()
        momentum = nil
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchStart = font.size
        case .changed:
            let size = (pinchStart * gesture.scale).rounded()
            if size != font.size, (8...28).contains(size) { onFontSizeChange?(size) }
        default:
            break
        }
    }

    // MARK: Selection

    @objc private func longPressed(_ gesture: UILongPressGestureRecognizer) {
        guard let point = contentPoint(at: gesture.location(in: self)) else { return }
        switch gesture.state {
        case .began:
            UISelectionFeedbackGenerator().selectionChanged()
            let word = TerminalSelection.word(in: characters(row: point.row), at: point)
            select(word, handles: false)
        case .changed:
            selection?.head = point
            redrawSelection()
        case .ended:
            placeHandles(visible: true)
            presentMenu(at: gesture.location(in: self))
        default:
            break
        }
    }

    /// Drags one end of the selection; the other stays put.
    @objc private func handleDragged(_ gesture: UIPanGestureRecognizer) {
        guard let handle = gesture.view as? TerminalSelectionHandle, let selection else { return }
        let location = gesture.location(in: self)
        switch gesture.state {
        case .began:
            editMenu?.dismissMenu()
            handleDrag = (handle.end == .start ? selection.end : selection.start,
                          CGPoint(x: handle.edge.x - location.x, y: handle.edge.y - location.y))
        case .changed:
            guard let drag = handleDrag else { return }
            // The edge sits between cells: nudge half a cell into the one it marks.
            let nudge = handle.end == .start ? font.cellWidth / 2 : -font.cellWidth / 2
            let edge = CGPoint(x: location.x + drag.offset.x + nudge, y: location.y + drag.offset.y)
            guard let point = contentPoint(at: edge) else { return }
            let moved = TerminalSelection(anchor: drag.fixed, head: point)
            guard moved != selection else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            self.selection = moved
            redrawSelection()
        default:
            handleDrag = nil
            placeHandles()
            presentMenu(at: handle.center)
        }
    }

    private func presentMenu(at location: CGPoint) {
        editMenu?.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: location))
    }

    private func contentPoint(at location: CGPoint) -> TerminalPoint? {
        guard let grid = controller.grid, !rowLayers.isEmpty else { return nil }
        let row = Int(floor((location.y - padding.top) / font.cellHeight))
        let column = Int(floor((location.x - padding.left) / font.cellWidth))
        let clampedRow = min(max(row, 0), rowLayers.count - 1)
        return TerminalPoint(row: grid.history.count - grid.scrollOffset + clampedRow,
                             column: min(max(column, 0), Int(gridSize.cols) - 1))
    }

    /// A content row's characters, one per column.
    private func characters(row: Int) -> [Character] {
        TerminalText.characters(controller.grid?.contentRow(row) ?? [])
    }

    var selectedText: String? {
        selection?.text(characters: characters(row:))
    }

    private func select(_ selection: TerminalSelection, handles: Bool) {
        self.selection = selection
        redrawSelection()
        placeHandles(visible: handles)
    }

    /// Everything fetched: the history read so far and the screen.
    private func selectAllContent() {
        guard let grid = controller.grid, grid.contentRowCount > 0 else { return }
        select(.rows(0...(grid.contentRowCount - 1), columns: Int(gridSize.cols)), handles: true)
        presentMenu(at: CGPoint(x: bounds.midX, y: bounds.midY))
    }

    private func copySelection() {
        guard let text = selectedText else { return }
        UIPasteboard.general.string = text
        clearSelection()
    }

    /// The rows on screen now, history included when scrolled back.
    var visibleText: String {
        guard let grid = controller.grid, !rowLayers.isEmpty else { return "" }
        let first = grid.history.count - grid.scrollOffset
        return grid.text(rows: first...(first + rowLayers.count - 1))
    }

    func copyScreen() {
        UIPasteboard.general.string = visibleText
        clearSelection()
    }

    func copyLastOutput() {
        guard let text = controller.grid?.lastOutputText else { return }
        UIPasteboard.general.string = text
        clearSelection()
    }

    private func clearSelection() {
        guard selection != nil else { return }
        selection = nil
        handleDrag = nil
        redrawSelection()
        placeHandles(visible: false)
    }

    private func redrawSelection() {
        dirty.full = true
        flushChanges()
    }

    /// Puts the handles at the selection's ends, hiding any scrolled out of view.
    private func placeHandles(visible: Bool? = nil) {
        if let visible { handlesWanted = visible && selection != nil }
        guard let selection, let grid = controller.grid, handlesWanted else {
            startHandle.isHidden = true
            endHandle.isHidden = true
            return
        }
        let first = grid.history.count - grid.scrollOffset
        let color = UIColor(cgColor: palette.cgColor(palette.cursor))
        for (handle, point) in [(startHandle, selection.start), (endHandle, selection.end)] {
            let row = point.row - first
            guard (0..<rowLayers.count).contains(row) else {
                handle.isHidden = true
                continue
            }
            let column = handle.end == .start ? point.column : point.column + 1
            let x = padding.left + CGFloat(column) * font.cellWidth
            let top = padding.top + CGFloat(row) * font.cellHeight
            handle.tintColor = color
            handle.place(edgeX: x, top: top, cellHeight: font.cellHeight)
            handle.isHidden = false
        }
    }

    // MARK: Hit testing

    private func cell(at location: CGPoint) -> (col: UInt16, row: UInt16)? {
        guard gridSize.cols > 0 else { return nil }
        let col = Int(floor((location.x - padding.left) / font.cellWidth))
        let row = Int(floor((location.y - padding.top) / font.cellHeight))
        return (UInt16(min(max(col, 0), Int(gridSize.cols) - 1)), UInt16(min(max(row, 0), Int(gridSize.rows) - 1)))
    }

    private func link(at location: CGPoint) -> URL? {
        guard let grid = controller.grid, grid.scrollOffset == 0, let cell = cell(at: location) else { return nil }
        let span = grid.links.row(cell.row, size: grid.size).first { cell.col >= $0.start && cell.col < $0.end }
        return span.flatMap { LinkPolicy.terminalLink($0.uri) }
    }

    /// Opens a terminal's link only once the person saw where it goes: an
    /// OSC 8 link's text need not match its target.
    private func confirmOpening(_ url: URL) {
        var responder: UIResponder? = self
        while let current = responder, !(current is UIViewController) { responder = current.next }
        guard let presenter = responder as? UIViewController else { return }
        let alert = UIAlertController(title: "Open Link?", message: url.absoluteString, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Open", style: .default) { _ in
            guard LinkPolicy.isWeb(url) else { return }
            UIApplication.shared.open(url)
        })
        presenter.present(alert, animated: true)
    }

    // MARK: VoiceOver

    private func accessibilityActions() -> [UIAccessibilityCustomAction] {
        [
            UIAccessibilityCustomAction(name: "Read Last Output") { [weak self] _ in
                self?.readLastOutput()
                return true
            },
            UIAccessibilityCustomAction(name: "Copy Last Output") { [weak self] _ in
                guard let self, controller.grid?.lastOutputText != nil else { return false }
                copyLastOutput()
                UIAccessibility.post(notification: .announcement, argument: "Copied")
                return true
            },
            UIAccessibilityCustomAction(name: "Copy Screen") { [weak self] _ in
                self?.copyScreen()
                UIAccessibility.post(notification: .announcement, argument: "Copied")
                return true
            },
            UIAccessibilityCustomAction(name: "Paste") { [weak self] _ in
                self?.paste()
                return true
            },
            UIAccessibilityCustomAction(name: "Find") { [weak self] _ in
                self?.onFind?()
                return true
            },
        ]
    }

    /// Speaks what the last command printed; without prompt marks from the
    /// shell, the screen's last lines instead.
    private func readLastOutput() {
        guard let grid = controller.grid else { return }
        let text: String
        if let output = grid.lastOutputText, !output.isEmpty {
            text = output
        } else {
            let screen = grid.screenText(lines: Int(grid.size.rows)).trimmingCharacters(in: .whitespacesAndNewlines)
            text = screen.isEmpty ? "No output" : screen
        }
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    override var accessibilityValue: String? {
        get {
            if case .ended(let reason) = controller.state { return reason }
            return controller.displayTitle
        }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        becomeFirstResponder()
        return true
    }

    /// Three-finger swipes scroll history a screen at a time.
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let page = max(1, rowLayers.count - 1)
        switch direction {
        case .up: controller.scroll(by: -page)
        case .down: controller.scroll(by: page)
        default: return false
        }
        let scrolledBack = controller.grid?.scrollOffset ?? 0
        UIAccessibility.post(notification: .pageScrolled,
                             argument: scrolledBack > 0 ? "\(scrolledBack) lines back" : "Live output")
        return true
    }
}

extension TerminalView: UIAccessibilityReadingContent {
    private var visibleRowCount: Int { controller.grid == nil ? 0 : rowLayers.count }

    func accessibilityLineNumber(for point: CGPoint) -> Int {
        let local = window?.windowScene?.screen.coordinateSpace.convert(point, to: self) ?? point
        let row = Int(floor((local.y - padding.top) / font.cellHeight))
        return (0..<visibleRowCount).contains(row) ? row : NSNotFound
    }

    func accessibilityContent(forLineNumber lineNumber: Int) -> String? {
        guard let grid = controller.grid, (0..<visibleRowCount).contains(lineNumber) else { return nil }
        return TerminalText.line(grid.visibleRow(lineNumber))
    }

    func accessibilityFrame(forLineNumber lineNumber: Int) -> CGRect {
        guard (0..<visibleRowCount).contains(lineNumber) else { return .zero }
        let row = CGRect(x: 0, y: padding.top + CGFloat(lineNumber) * font.cellHeight, width: bounds.width,
                         height: font.cellHeight)
        return UIAccessibility.convertToScreenCoordinates(row, in: self)
    }

    func accessibilityPageContent() -> String? {
        visibleText
    }
}

extension TerminalView: UIEditMenuInteractionDelegate {
    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        var actions: [UIMenuElement] = []
        if selection != nil {
            actions.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                self?.copySelection()
            })
        }
        if UIPasteboard.general.hasStrings {
            actions.append(UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
                self?.paste()
            })
        }
        actions.append(UIAction(title: "Select All", image: UIImage(systemName: "selection.pin.in.out")) { [weak self] _ in
            self?.selectAllContent()
        })
        actions.append(UIAction(title: "Copy Screen", image: UIImage(systemName: "rectangle.on.rectangle")) { [weak self] _ in
            self?.copyScreen()
        })
        if controller.grid?.lastOutputText != nil {
            actions.append(UIAction(title: "Copy Last Output", image: UIImage(systemName: "text.below.photo")) { [weak self] _ in
                self?.copyLastOutput()
            })
        }
        if onFind != nil {
            actions.append(UIAction(title: "Find…", image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
                self?.clearSelection()
                self?.onFind?()
            })
        }
        return UIMenu(children: actions)
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration,
                             animator: any UIEditMenuInteractionAnimating) {}
}

/// A grab handle at one end of the terminal's selection: a bar along the
/// edge of the end cell with a knob above the start or below the end, in a
/// touch area at least 44 points square.
final class TerminalSelectionHandle: UIView {
    let end: TerminalSelection.End
    /// The middle of the edge it marks, in the terminal's coordinates.
    private(set) var edge: CGPoint = .zero
    private let bar = CALayer()
    private let knob = CALayer()
    private static let knobSide: CGFloat = 12
    private static let touch: CGFloat = 44

    init(end: TerminalSelection.End) {
        self.end = end
        super.init(frame: .zero)
        layer.addSublayer(bar)
        layer.addSublayer(knob)
        knob.cornerRadius = Self.knobSide / 2
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        bar.backgroundColor = tintColor.cgColor
        knob.backgroundColor = tintColor.cgColor
    }

    /// Stands the bar on the cell edge at `edgeX`, spanning the row at `top`.
    func place(edgeX: CGFloat, top: CGFloat, cellHeight: CGFloat) {
        let height = max(Self.touch, cellHeight + Self.knobSide + 8)
        let y = end == .start ? top + cellHeight - height : top
        frame = CGRect(x: edgeX - Self.touch / 2, y: y, width: Self.touch, height: height)
        edge = CGPoint(x: edgeX, y: top + cellHeight / 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let barTop = end == .start ? height - cellHeight - Self.knobSide / 2 : 0
        bar.frame = CGRect(x: Self.touch / 2 - 1, y: barTop, width: 2, height: cellHeight + Self.knobSide / 2)
        let knobY = end == .start ? barTop - Self.knobSide / 2 : cellHeight
        knob.frame = CGRect(x: (Self.touch - Self.knobSide) / 2, y: knobY, width: Self.knobSide, height: Self.knobSide)
        bar.backgroundColor = tintColor.cgColor
        knob.backgroundColor = tintColor.cgColor
        CATransaction.commit()
    }
}
