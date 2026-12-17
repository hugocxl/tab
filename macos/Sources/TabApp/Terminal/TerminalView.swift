import AppKit
import TabClient
import TabCore
import TabProtocol

/// What a terminal does besides typing, for menus and shortcuts.
public enum TerminalCommand: Hashable, Sendable {
    case copy
    case paste
    case selectAll
    case selectCommandOutput
    case clearScreen
    case scrollToTop
    case scrollToBottom
    case scrollPageUp
    case scrollPageDown
    case previousPrompt
    case nextPrompt
    case find
    case findNext
    case findPrevious
    case increaseFontSize(Double)
    case decreaseFontSize(Double)
    case resetFontSize
}

/// How a terminal handles a key: a built-in terminal key, or one of the
/// terminal's own shortcuts.
public enum TerminalKeyHandling: Equatable, Sendable {
    case binding(TerminalAction)
    case command(TerminalCommand)
}

/// What the shell provides to a terminal view: opening links, its menu items,
/// and notifications.
@MainActor public protocol TerminalViewDelegate: AnyObject {
    func terminalView(_ view: TerminalView, openURL url: URL)
    /// A file on this computer, at an optional line and column.
    func terminalView(_ view: TerminalView, openFile path: String, line: Int?, column: Int?)
    /// A file on the terminal's remote server: offer a read-only copy or the path.
    func terminalView(_ view: TerminalView, openRemoteFile path: String, line: Int?, column: Int?)
    /// The shell's items in the right-click menu.
    func terminalViewContextMenuItems(_ view: TerminalView) -> TerminalContextMenu.ShellItems
    func terminalView(_ view: TerminalView, perform item: TerminalContextMenu.Item)
    func terminalView(_ view: TerminalView, didChangeFocus focused: Bool)
}

public extension TerminalViewDelegate {
    func terminalView(_ view: TerminalView, openRemoteFile path: String, line: Int?, column: Int?) {}
    func terminalViewContextMenuItems(_ view: TerminalView) -> TerminalContextMenu.ShellItems {
        TerminalContextMenu.ShellItems()
    }
    func terminalView(_ view: TerminalView, perform item: TerminalContextMenu.Item) {}
    func terminalView(_ view: TerminalView, didChangeFocus focused: Bool) {}
}

/// The session side of a terminal view: input goes to the server, scrolling
/// pages history, and commands that need the session run there.
@MainActor protocol TerminalViewHost: AnyObject {
    var isLive: Bool { get }
    var isRemote: Bool { get }
    /// The terminal's folder on its server, for relative link paths.
    var linkDirectory: String? { get }
    func terminalView(_ view: TerminalView, send input: TerminalInput)
    /// Scrolls history by rows (positive is older), fetching pages as needed.
    func terminalView(_ view: TerminalView, scrollBy rows: Int)
    /// Scrolls to an offset above live output, fetching pages as needed.
    func terminalView(_ view: TerminalView, scrollTo offset: Int)
    func terminalView(_ view: TerminalView, perform command: TerminalCommand, at point: TerminalPoint?)
    func terminalView(_ view: TerminalView, dropFiles paths: [String])
    func terminalView(_ view: TerminalView, pasteImage png: Data)
    /// Saves dropped image data as a file on the terminal's server and pastes its path.
    func terminalView(_ view: TerminalView, dropImage png: Data)
    func terminalView(_ view: TerminalView, didChangeViewport viewport: Size)
    func terminalView(_ view: TerminalView, didChangeFocus focused: Bool)
}

/// A terminal's screen: draws the session's rows through a `TerminalRenderer`,
/// redrawing only rows that changed, and turns keys, the mouse, the input
/// method, pastes and drops into terminal input.
public final class TerminalView: NSView, NSTextInputClient, NSMenuItemValidation {
    public weak var delegate: TerminalViewDelegate?
    weak var host: TerminalViewHost?

    /// The screen shown, with fetched history and the scroll position.
    public private(set) var grid: RunGrid?
    public private(set) var settings: TerminalSettings
    public private(set) var palette: TerminalPalette
    public private(set) var fonts: TerminalFontSet
    public private(set) var metrics: TerminalMetrics
    public private(set) var layout: TerminalLayout
    /// The pane card's own inset, subtracted from the configured padding.
    public var basePadding: CGFloat = 0 { didSet { if basePadding != oldValue { relayout() } } }
    /// Font size for this pane, when changed with Cmd+= / Cmd+-.
    public private(set) var fontSize: Double

    public private(set) var selection: TerminalSelection?
    public internal(set) var inputModes = InputModes()
    /// Set from the session: whether the program asked the cursor to blink.
    public var cursorBlinks = true { didSet { if cursorBlinks != oldValue { syncBlink() } } }
    /// How far the rows sit below their places while smooth scrolling
    /// reveals part of the row above.
    public private(set) var smoothOffset: CGFloat = 0
    /// Terminal shortcuts that are app shortcuts in the menu bar; the view
    /// handles them while focused so they work in any host. The shell can
    /// replace them with the user's keymap.
    public var shortcuts: [KeyChord: TerminalCommand] = TerminalView.defaultShortcuts
    /// Turns off the built-in terminal keys (Cmd+K, Shift+Return…).
    public var builtInBindingsEnabled = true
    /// The find state whose matches are highlighted.
    public var find: TerminalFind? { didSet { if find != oldValue { needsDisplay = true } } }

    let renderer: TerminalRenderer
    let scrollbar = TerminalScrollbar()
    private var dirty: [CGRect] = []
    private var preparedState: TerminalRenderState?
    private var emptyGrid: RunGrid?
    private var markedText = ""
    private var markedSelection = NSRange(location: 0, length: 0)
    private var pendingKey: KeyEvent?
    private var pendingKeyCode: UInt16?
    private var pressed: [UInt16: KeyEvent] = [:]
    private var blinkTimer: Timer?
    private var blinkVisible = true
    private var focused = false
    private var link: TerminalLinkCandidate?
    private var dragUnit: DragUnit?
    private var selectionFingerprint: [String] = []
    private var heldButtons: Set<MouseButton> = []
    private var lastMouse: MouseEvent?
    private var wheelScroll = TerminalScrollAccumulator()
    private var historyScroll = TerminalScrollAccumulator()
    private var trackingArea: NSTrackingArea?
    private var lastCursorRow: Int?
    /// Allows offscreen hosts to capture copies without the pasteboard service.
    var selectionCopyHandler: ((String) -> Void)?

    private enum DragUnit {
        case cell
        case word(TerminalSelection)
        case line(TerminalSelection)
    }

    public static let defaultShortcuts: [KeyChord: TerminalCommand] = {
        let entries: [(String, TerminalCommand)] = [
            ("cmd-c", .copy), ("cmd-v", .paste), ("cmd-f", .find), ("cmd-g", .findNext),
            ("cmd-shift-g", .findPrevious), ("cmd-up", .previousPrompt), ("cmd-down", .nextPrompt),
            ("cmd-=", .increaseFontSize(1)), ("cmd-shift-=", .increaseFontSize(1)), ("cmd-minus", .decreaseFontSize(1)),
        ]
        return Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            (try? KeyChord(entry.0)).map { ($0, entry.1) }
        })
    }()

    public init(settings: TerminalSettings, palette: TerminalPalette, renderer: TerminalRenderer? = nil) {
        self.settings = settings
        self.palette = palette
        self.renderer = renderer ?? CoreTextRenderer()
        fontSize = settings.fontSize
        fonts = TerminalFontSet(settings: settings)
        metrics = TerminalMetrics(fonts: fonts, settings: settings, scale: NSScreen.main?.backingScaleFactor ?? 2)
        layout = TerminalLayout(bounds: .zero, metrics: metrics)
        super.init(frame: .zero)
        dirty.reserveCapacity(128)
        wantsLayer = true
        clipsToBounds = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        registerForDraggedTypes([.fileURL, .string, .png, .tiff] + NSFilePromiseReceiver.readableDraggedTypes.map {
            NSPasteboard.PasteboardType($0)
        })
        scrollbar.onScroll = { [weak self] offset in
            guard let self else { return }
            self.host?.terminalView(self, scrollTo: Int(offset.rounded()))
        }
        addSubview(scrollbar)
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("Terminal")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    public override var isFlipped: Bool { true }
    public override var isOpaque: Bool { !palette.transparentBackground }
    public override var acceptsFirstResponder: Bool { true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Configuration

    /// Applies new terminal settings and colors, re-measuring the font when
    /// it changed.
    public func configure(settings: TerminalSettings, palette: TerminalPalette) {
        let fontChanged = settings.fontFamily != self.settings.fontFamily || settings.fontStyle != self.settings.fontStyle
            || settings.fallbackFonts != self.settings.fallbackFonts || settings.fontSize != self.settings.fontSize
            || settings.characterSpacing != self.settings.characterSpacing || settings.lineHeight != self.settings.lineHeight
            || settings.ligatures != self.settings.ligatures || settings.fontSmoothing != self.settings.fontSmoothing
        let blinkChanged = settings.cursorBlink != self.settings.cursorBlink
        if settings.fontSize != self.settings.fontSize { fontSize = settings.fontSize }
        let redraw = settings.roundedSelection != self.settings.roundedSelection
            || settings.forceCursorStyle != self.settings.forceCursorStyle
        self.settings = settings
        let paletteChanged = palette != self.palette
        self.palette = palette
        if blinkChanged {
            blinkTimer?.invalidate()
            blinkTimer = nil
        }
        if !settings.smoothScrolling { resetSmoothScroll() }
        if fontChanged {
            remeasure()
        } else {
            relayout()
        }
        if paletteChanged {
            renderer.invalidateAll()
            scrollbar.thumbColor = NSColor(cgColor: palette.cgColor(palette.foreground, alpha: 0.3)) ?? .gray
        }
        if paletteChanged || redraw { needsDisplay = true }
        syncBlink()
    }

    /// Changes this pane's font size; `nil` goes back to the configured size.
    public func setFontSize(_ size: Double?) {
        let next = min(max(size ?? settings.fontSize, 1), 256)
        guard next != fontSize else { return }
        fontSize = next
        remeasure()
    }

    private func remeasure() {
        fonts = TerminalFontSet(settings: settings, size: fontSize)
        metrics = TerminalMetrics(fonts: fonts, settings: settings, scale: window?.backingScaleFactor ?? metrics.scale)
        renderer.invalidateAll()
        relayout(force: true)
    }

    private func relayout(force: Bool = false) {
        let next = TerminalLayout(bounds: bounds, metrics: metrics, basePadding: basePadding)
        guard force || next != layout else { return }
        let viewportChanged = next.viewport != layout.viewport
        layout = next
        scrollbar.frame = CGRect(x: bounds.maxX - TerminalScrollbar.width * 2 - TerminalScrollbar.edgeGap,
                                 y: bounds.minY, width: TerminalScrollbar.width * 2 + TerminalScrollbar.edgeGap,
                                 height: bounds.height)
        needsDisplay = true
        if viewportChanged || force, bounds.width > 0, bounds.height > 0 {
            host?.terminalView(self, didChangeViewport: layout.viewport)
        }
    }

    /// The grid size that fits the view.
    public var viewport: Size { layout.viewport }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        relayout()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor, scale != metrics.scale else { return }
        remeasure()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            if window.backingScaleFactor != metrics.scale { remeasure() }
        }
        windowKeyChanged()
    }

    // MARK: Grid

    /// Replaces the grid, such as with a session's first or cached screen.
    /// A screen like the one shown, as when a pane comes back to a terminal
    /// that changed little meanwhile, redraws only the rows that differ.
    public func setGrid(_ grid: RunGrid?) {
        let previous = self.grid
        let wasSmoothScrolling = smoothOffset != 0
        self.grid = grid
        resetSmoothScroll()
        _ = self.grid?.takeChanges()
        lastCursorRow = grid.map { Int($0.cursor.row) }
        validateSelection()
        if !wasSmoothScrolling, let previous, let grid, let rows = Self.changedRows(from: previous, to: grid) {
            let visible = rows.filteredIndexSet { $0 < Int(layout.viewport.rows) }
            renderer.invalidate(rows: visible)
            for row in visible { setNeedsDisplay(layout.rowRect(row)) }
        } else {
            needsDisplay = true
        }
        updateScrollbar()
    }

    /// The screen rows that differ between two grids following live output
    /// at the same size, or `nil` when anything may differ.
    static func changedRows(from old: RunGrid, to new: RunGrid) -> IndexSet? {
        guard old.size == new.size, old.scrollOffset == 0, new.scrollOffset == 0, old.graphics == new.graphics,
              old.rows.count == new.rows.count else { return nil }
        var changed = IndexSet()
        for row in new.rows.indices where old.rows[row] != new.rows[row] { changed.insert(row) }
        if old.cursor != new.cursor {
            changed.insert(Int(old.cursor.row))
            changed.insert(Int(new.cursor.row))
        }
        return changed
    }

    /// The host started or stopped being live, which shows or hides the
    /// cursor and nothing else.
    public func liveStateDidChange() {
        invalidateCursor()
        syncBlink()
    }

    /// Changes the grid in place and redraws only what changed. Returns
    /// whether anything visible was invalidated.
    @discardableResult
    public func updateGrid(_ body: (inout RunGrid) -> Void) -> Bool {
        guard grid != nil else { return false }
        let graphicsBefore = grid?.graphics.map(GraphicsIdentity.init)
        let cursorBefore = grid?.cursor
        body(&grid!)
        guard var changes = grid?.takeChanges() else { return false }
        changes.cursor = changes.cursor && cursorBefore != grid?.cursor
        var invalidated = invalidate(changes)
        if grid?.graphics.map(GraphicsIdentity.init) != graphicsBefore {
            needsDisplay = true
            invalidated = true
        }
        validateSelection()
        updateScrollbar()
        if changes.full { syncBlink() }
        return invalidated
    }

    private func invalidate(_ changes: GridChanges) -> Bool {
        guard let grid, !changes.isEmpty else { return false }
        if changes.full {
            needsDisplay = true
            return true
        }
        let rows = Int(layout.viewport.rows)
        var touched = IndexSet()
        for row in changes.rows {
            let visible = row + grid.scrollOffset
            if visible >= 0, visible < rows { touched.insert(visible) }
        }
        if changes.cursor {
            let current = grid.scrollOffset == 0 ? Int(grid.cursor.row) : nil
            for row in [lastCursorRow, current].compactMap({ $0 }) where row < rows { touched.insert(row) }
            lastCursorRow = current
            restartBlinkPhase()
        }
        renderer.invalidate(rows: touched)
        for row in touched { setNeedsDisplay(layout.rowRect(row)) }
        return !touched.isEmpty
    }

    // MARK: Drawing

    public override func viewWillDraw() {
        super.viewWillDraw()
        prepareRows()
    }

    /// Lays out and rasterizes the visible rows ahead of the first draw, as
    /// for a pane readied while its tab is hidden, so showing it only copies
    /// them.
    public func prerender() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        prepareRows()
    }

    private func prepareRows() {
        if grid == nil, emptyGrid?.size != layout.viewport {
            emptyGrid = RunGrid(saved: SavedScreen(size: layout.viewport, rows: [], cursor: Cursor(visible: false)))
        }
        guard let grid = grid ?? emptyGrid else { return }
        let state = TerminalRenderState(
            grid: grid, layout: layout, metrics: metrics, fonts: fonts, palette: palette, cursor: cursorState(grid),
            selection: selection, find: find, link: link, markedText: markedText.isEmpty ? nil : markedText,
            roundedSelection: settings.roundedSelection, smoothOffset: smoothOffset)
        renderer.prepare(state)
        preparedState = state
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        dirty.removeAll(keepingCapacity: true)
        var rects: UnsafePointer<NSRect>?
        var count = 0
        getRectsBeingDrawn(&rects, count: &count)
        if let rects, count > 0 {
            for index in 0..<count { dirty.append(rects[index]) }
        } else {
            dirty.append(dirtyRect)
        }
        guard let state = preparedState else { return }
        renderer.draw(state, dirty: dirty, in: context)
    }

    private func cursorState(_ grid: RunGrid) -> TerminalCursorState {
        let live = host?.isLive ?? true
        let visible = live && focused && blinkVisible && grid.scrollOffset == 0 && grid.cursor.visible
            && grid.cursor.col < grid.size.cols && Int(grid.cursor.row) < Int(layout.viewport.rows)
        return TerminalCursorState(visible: visible || !markedText.isEmpty && focused,
                                   shape: settings.forceCursorStyle ? palette.cursorStyle : grid.cursor.shape,
                                   row: Int(grid.cursor.row), column: Int(grid.cursor.col))
    }

    // MARK: Cursor blink

    private var shouldBlink: Bool {
        guard settings.cursorBlink != .off, cursorBlinks || settings.forceCursorStyle else { return false }
        guard let grid, focused, host?.isLive ?? true, grid.scrollOffset == 0,
              grid.cursor.visible, markedText.isEmpty else { return false }
        return true
    }

    private func syncBlink() {
        guard shouldBlink else {
            blinkTimer?.invalidate()
            blinkTimer = nil
            if !blinkVisible {
                blinkVisible = true
                invalidateCursor()
            }
            return
        }
        guard blinkTimer == nil else { return }
        let timer = Timer(timeInterval: settings.cursorBlink.interval ?? 0.53, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated {
                guard self.shouldBlink else { return self.syncBlink() }
                self.blinkVisible.toggle()
                self.invalidateCursor()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        blinkTimer = timer
    }

    private func restartBlinkPhase() {
        if !blinkVisible {
            blinkVisible = true
            invalidateCursor()
        }
        if blinkTimer != nil {
            blinkTimer?.invalidate()
            blinkTimer = nil
        }
        syncBlink()
    }

    private func invalidateCursor() {
        guard let grid, grid.scrollOffset == 0 else { return }
        setNeedsDisplay(layout.rowRect(Int(grid.cursor.row)))
    }

    // MARK: Focus

    public override func becomeFirstResponder() -> Bool {
        windowKeyChanged()
        return true
    }

    public override func resignFirstResponder() -> Bool {
        DispatchQueue.main.async { [weak self] in self?.windowKeyChanged() }
        setFocused(false)
        return true
    }

    /// The user is typing here: the app is active, the window is key and
    /// this terminal is its first responder.
    var isFocusedForTyping: Bool {
        NSApp.isActive && window?.isKeyWindow == true && window?.firstResponder === self && !isHiddenOrHasHiddenAncestor
    }

    @objc private func windowKeyChanged() {
        let focused = window?.isKeyWindow == true && window?.firstResponder === self
        setFocused(focused)
    }

    private func setFocused(_ value: Bool) {
        guard value != focused else { return }
        focused = value
        if !value {
            releaseKeys()
            releaseButtons()
            if !markedText.isEmpty {
                markedText = ""
                inputContext?.discardMarkedText()
            }
            dragUnit = nil
        }
        blinkVisible = true
        syncBlink()
        invalidateCursor()
        host?.terminalView(self, didChangeFocus: value)
        delegate?.terminalView(self, didChangeFocus: value)
    }

    public var isFocused: Bool { focused }

    // MARK: Keyboard

    /// How the terminal handles `event`, if it is one of its key bindings or
    /// shortcuts. The shell asks before running app shortcuts.
    public func handledShortcut(_ event: NSEvent) -> TerminalKeyHandling? {
        guard let chord = KeyMapping.chord(event) else { return nil }
        if builtInBindingsEnabled, let action = TerminalAction.defaults[chord] { return .binding(action) }
        return shortcuts[chord].map(TerminalKeyHandling.command)
    }

    /// Whether the terminal takes `event` while focused: its keys and
    /// shortcuts, and every key without Command (those go to the program).
    public func canHandle(_ event: NSEvent) -> Bool {
        handledShortcut(event) != nil || !event.modifierFlags.contains(.command)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self, markedText.isEmpty,
              let handling = handledShortcut(event) else { return super.performKeyEquivalent(with: event) }
        perform(handling, event: event)
        return true
    }

    public override func keyDown(with event: NSEvent) {
        if !markedText.isEmpty {
            interpretKeyEvents([event])
            return
        }
        if let handling = handledShortcut(event) {
            perform(handling, event: event)
            return
        }
        if event.modifierFlags.contains(.command) { return }
        let usLayout = KeyboardLayout.isUS
        if KeyMapping.usesTextInput(event, optionKey: settings.optionKey, usLayout: usLayout) {
            pendingKey = KeyMapping.keyEvent(event, optionKey: settings.optionKey, usLayout: usLayout)
            pendingKeyCode = event.keyCode
            interpretKeyEvents([event])
            pendingKey = nil
            pendingKeyCode = nil
            return
        }
        sendKey(KeyMapping.keyEvent(event, optionKey: settings.optionKey, usLayout: usLayout), code: event.keyCode)
    }

    public override func keyUp(with event: NSEvent) {
        guard let press = pressed.removeValue(forKey: event.keyCode) else { return }
        var release = press
        release.consumedModifiers = []
        release.action = .release
        release.text = ""
        release.modifiers = KeyMapping.keyModifiers(event.modifierFlags)
        host?.terminalView(self, send: .key(release))
    }

    public override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        updateLinkHover(at: window?.mouseLocationOutsideOfEventStream, flags: event.modifierFlags)
    }

    private func perform(_ handling: TerminalKeyHandling, event: NSEvent) {
        switch handling {
        case .command(let command):
            perform(command)
        case .binding(let action):
            perform(action, event: event)
        }
    }

    private func perform(_ action: TerminalAction, event: NSEvent) {
        switch action {
        case .text(let bytes):
            guard prepareInput() else { return }
            host?.terminalView(self, send: .bytes(Data(bytes)))
        case .paste: perform(.paste)
        case .selectAll: perform(.selectAll)
        case .clearScreen: perform(.clearScreen)
        case .scrollTop: perform(.scrollToTop)
        case .scrollBottom: perform(.scrollToBottom)
        case .scrollPageUp: perform(.scrollPageUp)
        case .scrollPageDown: perform(.scrollPageDown)
        case .resetFontSize: perform(.resetFontSize)
        }
    }

    /// Runs a terminal command, from a shortcut, a menu or the shell.
    public func perform(_ command: TerminalCommand, at point: TerminalPoint? = nil) {
        switch command {
        case .copy:
            copySelection()
        case .paste:
            pasteClipboard()
        case .selectAll:
            guard let grid else { return }
            select(TerminalSelection.all(in: grid))
        case .scrollToTop:
            host?.terminalView(self, scrollBy: Int.max / 2)
        case .scrollToBottom:
            host?.terminalView(self, scrollTo: 0)
        case .scrollPageUp:
            host?.terminalView(self, scrollBy: Int(layout.viewport.rows))
        case .scrollPageDown:
            host?.terminalView(self, scrollBy: -Int(layout.viewport.rows))
        case .increaseFontSize(let amount):
            setFontSize(fontSize + amount)
        case .decreaseFontSize(let amount):
            setFontSize(fontSize - amount)
        case .resetFontSize:
            setFontSize(nil)
        case .selectCommandOutput, .clearScreen, .previousPrompt, .nextPrompt, .find, .findNext, .findPrevious:
            host?.terminalView(self, perform: command, at: point)
        }
    }

    private func sendKey(_ event: KeyEvent, code: UInt16? = nil) {
        guard (try? TerminalInput.key(event).validate()) != nil, prepareInput() else { return }
        if let code, pressed.count < 64 || pressed[code] != nil { pressed[code] = event }
        host?.terminalView(self, send: .key(event))
    }

    private func releaseKeys() {
        let keys = pressed
        pressed = [:]
        for (_, press) in keys {
            var release = press
            release.consumedModifiers = []
            release.action = .release
            release.text = ""
            host?.terminalView(self, send: .key(release))
        }
    }

    /// Before input: back to live output and show the cursor. Returns
    /// whether the terminal takes input.
    private func prepareInput() -> Bool {
        guard host?.isLive ?? false else { return false }
        resetSmoothScroll()
        if let grid, grid.scrollOffset > 0 {
            host?.terminalView(self, scrollTo: 0)
        }
        restartBlinkPhase()
        return true
    }

    // MARK: NSTextInputClient

    public func insertText(_ string: Any, replacementRange: NSRange) {
        let inserted = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let text = Self.replacingMarkedText(markedText, with: inserted, range: replacementRange)
        let hadMarked = !markedText.isEmpty
        markedText = ""
        markedSelection = NSRange(location: 0, length: 0)
        if hadMarked { invalidateCursor() }
        guard !text.isEmpty else { return }
        if var key = pendingKey {
            pendingKey = nil
            key.text = text
            if (try? TerminalInput.key(key).validate()) != nil {
                sendKey(key, code: pendingKeyCode)
                pendingKeyCode = nil
                return
            }
        }
        guard prepareInput() else { return }
        for chunk in TerminalPaste.chunks(text) { host?.terminalView(self, send: .text(chunk)) }
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard host?.isLive ?? false else { return }
        if let grid, grid.scrollOffset > 0 { host?.terminalView(self, scrollTo: 0) }
        let inserted = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        markedText = Self.replacingMarkedText(markedText, with: inserted, range: replacementRange)
        let length = (markedText as NSString).length
        let start = replacementRange.location == NSNotFound ? 0 : min(replacementRange.location, length)
        let location = min(start + selectedRange.location, length)
        markedSelection = NSRange(location: location, length: min(selectedRange.length, length - location))
        pendingKey = nil
        syncBlink()
        invalidateCursor()
    }

    public func unmarkText() {
        let text = markedText
        markedText = ""
        markedSelection = NSRange(location: 0, length: 0)
        pendingKey = nil
        if !text.isEmpty { insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        syncBlink()
        invalidateCursor()
    }

    /// Replaces the input method's UTF-16 range, preserving complete characters.
    static func replacingMarkedText(_ original: String, with text: String, range: NSRange) -> String {
        guard range.location != NSNotFound, !original.isEmpty else { return text }
        let string = original as NSString
        let location = min(range.location, string.length)
        let clamped = NSRange(location: location, length: min(range.length, string.length - location))
        let complete = string.rangeOfComposedCharacterSequences(for: clamped)
        return string.replacingCharacters(in: complete, with: text)
    }

    public func selectedRange() -> NSRange {
        markedText.isEmpty ? NSRange(location: 0, length: 0) : markedSelection
    }

    public func markedRange() -> NSRange {
        markedText.isEmpty ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: 0, length: markedText.utf16.count)
    }

    public func hasMarkedText() -> Bool { !markedText.isEmpty }

    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?)
        -> NSAttributedString? {
        let text = markedText as NSString
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        actualRange?.pointee = clamped
        return NSAttributedString(string: text.substring(with: clamped))
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let grid, let window else { return .zero }
        let rect = layout.cellRect(row: Int(grid.cursor.row), column: Int(grid.cursor.col))
        return window.convertToScreen(convert(rect, to: nil))
    }

    public func characterIndex(for point: NSPoint) -> Int { 0 }

    public override func doCommand(by selector: Selector) {
        guard let key = pendingKey else { return }
        pendingKey = nil
        sendKey(key, code: pendingKeyCode)
        pendingKeyCode = nil
    }

    // MARK: Selection

    /// The cell under a point in view coordinates; `nearest` rounds to the
    /// closest cell edge, for selection boundaries.
    public func point(at location: CGPoint, nearest: Bool = false) -> TerminalPoint? {
        guard let grid else { return nil }
        let x = (location.x - layout.grid.minX) / layout.cellWidth
        let column = nearest ? x.rounded() : x.rounded(.down)
        let rows = max(1, Int(layout.viewport.rows))
        let y = (location.y - smoothOffset - layout.grid.minY) / layout.cellHeight
        let row = min(max(Int(y.rounded(.down)), 0), rows - 1)
        let clamped = UInt16(min(max(column, 0), CGFloat(grid.size.cols)))
        return TerminalPoint(row: row - grid.scrollOffset, column: clamped)
    }

    public func select(_ selection: TerminalSelection?) {
        let next = selection.flatMap { $0.isEmpty ? nil : $0 }
        guard next != self.selection else { return }
        self.selection = next
        selectionFingerprint = grid.flatMap { grid in next.map { $0.fingerprint(in: grid) } } ?? []
        needsDisplay = true
    }

    public func clearSelection() {
        select(nil)
        dragUnit = nil
    }

    /// Drops the selection when the text under it changed.
    private func validateSelection() {
        guard let selection, let grid else { return }
        if selection.fingerprint(in: grid) != selectionFingerprint { clearSelection() }
    }

    public var selectedText: String? {
        guard let selection, let grid else { return nil }
        let text = selection.text(in: grid)
        return text.isEmpty ? nil : text
    }

    @discardableResult
    public func copySelection(to pasteboard: NSPasteboard = .general) -> Bool {
        guard let text = selectedText else { return false }
        writeSelection(text, to: pasteboard)
        return true
    }

    private func writeSelection(_ text: String, to pasteboard: NSPasteboard) {
        if settings.copyAnimation { flashSelection() }
        if let selectionCopyHandler {
            selectionCopyHandler(text)
            return
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: Paste and drop

    public func pasteClipboard() {
        paste(from: NSPasteboard.general)
    }

    func paste(from pasteboard: NSPasteboard) {
        guard host?.isLive ?? false else { return }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [URL], !urls.isEmpty {
            host?.terminalView(self, dropFiles: urls.map(\.path))
            return
        }
        if let text = pasteboard.string(forType: .string) {
            pasteText(text)
            return
        }
        if let png = Self.pngData(pasteboard) {
            host?.terminalView(self, pasteImage: png)
        }
    }

    /// Sends text as a paste, bracketed by the engine when the program asked.
    public func pasteText(_ text: String) {
        guard !text.isEmpty, prepareInput() else { return }
        for chunk in TerminalPaste.chunks(text) { host?.terminalView(self, send: .paste(chunk)) }
    }

    static func pngData(_ pasteboard: NSPasteboard) -> Data? {
        if let data = pasteboard.data(forType: .png) { return data }
        guard let tiff = pasteboard.data(forType: .tiff), let image = NSBitmapImageRep(data: tiff) else { return nil }
        return image.representation(using: .png, properties: [:])
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        host?.isLive ?? false ? .copy : []
    }

    /// Drops paste file paths like a paste, but files that are only promised,
    /// such as the screenshot thumbnail's, are written to a temporary folder
    /// first, and bare image data becomes a file, since a program reading
    /// the clipboard on Ctrl+V would not see the dragged image.
    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard host?.isLive ?? false else { return false }
        let pasteboard = sender.draggingPasteboard
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [URL], !urls.isEmpty {
            host?.terminalView(self, dropFiles: urls.map(\.path))
            return true
        }
        if let promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil)
            as? [NSFilePromiseReceiver], !promises.isEmpty {
            receive(promises)
            return true
        }
        if let png = Self.pngData(pasteboard) {
            host?.terminalView(self, dropImage: png)
            return true
        }
        if let text = pasteboard.string(forType: .string) {
            pasteText(text)
            return true
        }
        return false
    }

    /// Waits for every promised file, then drops the ones that arrived together.
    private func receive(_ promises: [NSFilePromiseReceiver]) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Tab Drops", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            Log.terminal.error("drop folder: \(error.localizedDescription, privacy: .public)")
            return
        }
        var pending = promises.reduce(0) { $0 + max(1, $1.fileNames.count) }
        var received: [String] = []
        for promise in promises {
            promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: .main) { [weak self] url, error in
                MainActor.assumeIsolated {
                    if let error {
                        Log.terminal.error("drop: \(error.localizedDescription, privacy: .public)")
                    } else {
                        received.append(url.path)
                    }
                    pending -= 1
                    guard pending == 0, !received.isEmpty, let self else { return }
                    self.host?.terminalView(self, dropFiles: received)
                }
            }
        }
    }

    // MARK: Mouse

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect,
                                                         .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    private func reportsMouse(_ flags: NSEvent.ModifierFlags) -> Bool {
        TerminalMouseMapping.reports(flags: flags, modes: inputModes, live: host?.isLive ?? false)
    }

    private var reportsWheel: Bool {
        TerminalMouseMapping.reports(flags: [], modes: inputModes, live: host?.isLive ?? false, wheel: true)
    }

    private func location(_ event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let location = location(event)
        if event.modifierFlags.contains(.command), openLink(at: location) { return }
        if reportsMouse(event.modifierFlags) {
            sendMouse(.press, button: .left, at: location, flags: event.modifierFlags)
            return
        }
        guard let grid, let point = point(at: location, nearest: event.clickCount < 2) else { return }
        let rectangular = event.modifierFlags.contains(.option)
        switch event.clickCount {
        case 2:
            let word = TerminalSelection.word(at: self.point(at: location) ?? point, in: grid)
            dragUnit = .word(word)
            select(word)
        case 3...:
            let line = TerminalSelection.line(at: point, in: grid)
            dragUnit = .line(line)
            select(line)
        default:
            if event.modifierFlags.contains(.shift), var current = selection {
                current.head = point
                dragUnit = .cell
                dragOrigin = current
                select(current)
            } else {
                dragUnit = .cell
                select(nil)
                dragOrigin = TerminalSelection(anchor: point, head: point, rectangular: rectangular)
            }
        }
    }

    private var dragOrigin: TerminalSelection?

    public override func mouseDragged(with event: NSEvent) {
        let location = location(event)
        if heldButtons.contains(.left) {
            sendMouse(.motion, button: .left, at: location, flags: event.modifierFlags)
            return
        }
        guard let grid, let unit = dragUnit else { return }
        if location.y < layout.grid.minY {
            host?.terminalView(self, scrollBy: 1)
        } else if location.y > layout.grid.maxY {
            host?.terminalView(self, scrollBy: -1)
        }
        guard let point = point(at: location, nearest: true) else { return }
        switch unit {
        case .cell:
            guard var current = dragOrigin else { return }
            current.head = point
            current.rectangular = current.rectangular || event.modifierFlags.contains(.option)
            select(current)
        case .word(let origin):
            let word = TerminalSelection.word(at: self.point(at: location) ?? point, in: grid)
            select(Self.union(origin, word))
        case .line(let origin):
            select(Self.union(origin, TerminalSelection.line(at: point, in: grid)))
        }
    }

    public override func mouseUp(with event: NSEvent) {
        if heldButtons.contains(.left) {
            sendMouse(.release, button: .left, at: location(event), flags: event.modifierFlags)
            return
        }
        dragOrigin = nil
        guard dragUnit != nil else { return }
        dragUnit = nil
        if settings.copyOnSelect, let text = selectedText {
            writeSelection(text, to: .general)
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        let location = location(event)
        updateLinkHover(at: event.locationInWindow, flags: event.modifierFlags)
        if reportsMouse(event.modifierFlags) {
            sendMouse(.motion, button: nil, at: location, flags: event.modifierFlags)
        }
    }

    public override func mouseExited(with event: NSEvent) {
        setLink(nil)
    }

    public override func rightMouseDown(with event: NSEvent) {
        if reportsMouse(event.modifierFlags) {
            sendMouse(.press, button: .right, at: location(event), flags: event.modifierFlags)
            return
        }
        super.rightMouseDown(with: event)
    }

    public override func rightMouseUp(with event: NSEvent) {
        if heldButtons.contains(.right) {
            sendMouse(.release, button: .right, at: location(event), flags: event.modifierFlags)
            return
        }
        super.rightMouseUp(with: event)
    }

    public override func otherMouseDown(with event: NSEvent) {
        guard reportsMouse(event.modifierFlags) else { return }
        sendMouse(.press, button: Self.button(event.buttonNumber), at: location(event), flags: event.modifierFlags)
    }

    public override func otherMouseUp(with event: NSEvent) {
        let button = Self.button(event.buttonNumber)
        guard heldButtons.contains(button) else { return }
        sendMouse(.release, button: button, at: location(event), flags: event.modifierFlags)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        guard heldButtons.contains(.right) else { return }
        sendMouse(.motion, button: .right, at: location(event), flags: event.modifierFlags)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        let button = Self.button(event.buttonNumber)
        guard heldButtons.contains(button) else { return }
        sendMouse(.motion, button: button, at: location(event), flags: event.modifierFlags)
    }

    private static func button(_ number: Int) -> MouseButton {
        switch number {
        case 3: return .back
        case 4: return .forward
        default: return .middle
        }
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        if reportsMouse(event.modifierFlags) { return nil }
        let location = location(event)
        let shell = delegate?.terminalViewContextMenuItems(self) ?? TerminalContextMenu.ShellItems()
        let state = TerminalContextMenu.TerminalState(hasSelection: selection != nil, isLive: host?.isLive ?? false,
                                                      hasContent: grid != nil)
        let point = self.point(at: location)
        return TerminalContextMenu.menu(terminal: state, shell: shell) { [weak self] item in
            self?.performMenuItem(item, at: point)
        }
    }

    /// Runs a context menu item: the terminal's own, or the shell's.
    public func performMenuItem(_ item: TerminalContextMenu.Item, at point: TerminalPoint? = nil) {
        switch item {
        case .copy: perform(.copy)
        case .paste: perform(.paste)
        case .selectAll: perform(.selectAll)
        case .selectCommandOutput: perform(.selectCommandOutput, at: point)
        case .find: perform(.find)
        case .clear: perform(.clearScreen)
        default: delegate?.terminalView(self, perform: item)
        }
    }

    private func sendMouse(_ action: MouseAction, button: MouseButton?, scroll: ScrollDirection? = nil, at location: CGPoint,
                           flags: NSEvent.ModifierFlags) {
        guard host?.isLive ?? false else { return }
        let event = TerminalMouseMapping.event(action: action, button: button, scroll: scroll, location: location,
                                               layout: layout, flags: flags)
        if action == .motion, lastMouse == event { return }
        lastMouse = event
        if let button {
            if action == .press { heldButtons.insert(button) }
            if action == .release { heldButtons.remove(button) }
        }
        host?.terminalView(self, send: .mouse(event))
    }

    private func releaseButtons() {
        guard let last = lastMouse else { return }
        for button in heldButtons {
            host?.terminalView(self, send: .mouse(MouseEvent(action: .release, button: button, col: last.col,
                                                             row: last.row, modifiers: last.modifiers)))
        }
        heldButtons = []
        lastMouse = nil
        wheelScroll.reset()
    }

    public override func scrollWheel(with event: NSEvent) {
        let rows = TerminalMouseMapping.scrollRows(delta: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas,
                                                   cellHeight: layout.cellHeight)
        if TerminalMouseMapping.reports(flags: event.modifierFlags, modes: inputModes, live: host?.isLive ?? false,
                                       wheel: true) {
            historyScroll.reset()
            resetSmoothScroll()
            let whole = wheelScroll.consume(rows, reporting: true)
            if whole != 0, let grid, grid.scrollOffset > 0 { host?.terminalView(self, scrollTo: 0) }
            for _ in 0..<abs(whole) {
                sendMouse(.scroll, button: nil, scroll: whole > 0 ? .up : .down, at: location(event),
                          flags: event.modifierFlags)
            }
            return
        }
        wheelScroll.reset()
        if event.phase == .began || event.phase == .mayBegin { historyScroll.reset() }
        if settings.smoothScrolling, event.hasPreciseScrollingDeltas, find == nil {
            smoothScroll(rows)
            return
        }
        resetSmoothScroll()
        let whole = historyScroll.consume(rows, reporting: false)
        guard whole != 0 else { return }
        host?.terminalView(self, scrollBy: whole)
    }

    /// Scrolls history by a fraction of a row: whole rows page the history,
    /// and the rest shifts the rows down to reveal part of the row above.
    private func smoothScroll(_ rows: CGFloat) {
        guard let grid else { return }
        var (whole, fraction) = historyScroll.consumeFraction(rows)
        let offset = grid.scrollOffset
        let total = Int(clamping: grid.historyTotal)
        if offset + whole >= total {
            whole = total - offset
            fraction = 0
            historyScroll.reset()
        } else if offset + whole < 0 {
            whole = -offset
            fraction = 0
            historyScroll.reset()
        }
        if whole != 0 { host?.terminalView(self, scrollBy: whole) }
        setSmoothOffset(fraction * layout.cellHeight)
    }

    private func setSmoothOffset(_ offset: CGFloat) {
        let snapped = (offset * metrics.scale).rounded() / metrics.scale
        guard snapped != smoothOffset else { return }
        smoothOffset = snapped
        needsDisplay = true
    }

    private func resetSmoothScroll() {
        guard smoothOffset != 0 else { return }
        historyScroll.reset()
        smoothOffset = 0
        needsDisplay = true
    }

    /// Flashes the selection once as it is copied.
    private func flashSelection() {
        guard let selection, let grid, let layer else { return }
        let path = CGMutablePath()
        let radius = settings.roundedSelection ? min(layout.cellHeight / 4, 4) : 0
        for row in 0..<Int(layout.viewport.rows) {
            let screenRow = row - grid.scrollOffset
            let columns = selection.columns(row: screenRow, in: grid)
            guard !columns.isEmpty else { continue }
            let rect = layout.cellRect(row: row, column: Int(columns.lowerBound), width: columns.count)
                .offsetBy(dx: 0, dy: smoothOffset)
            let corners = SelectionCorners(columns, above: selection.columns(row: screenRow - 1, in: grid),
                                           below: selection.columns(row: screenRow + 1, in: grid))
            path.addPath(corners.path(rect, radius: radius))
        }
        guard !path.isEmpty else { return }
        let flash = CAShapeLayer()
        flash.frame = bounds
        var flip = CGAffineTransform(translationX: 0, y: bounds.height).scaledBy(x: 1, y: -1)
        flash.path = layer.isGeometryFlipped ? path : path.copy(using: &flip)
        flash.fillColor = palette.cgColor(palette.foreground, alpha: 0.35)
        flash.opacity = 0
        layer.addSublayer(flash)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.35
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { flash.removeFromSuperlayer() }
        flash.add(fade, forKey: "flash")
        CATransaction.commit()
    }

    private func updateScrollbar() {
        guard let grid else {
            scrollbar.hide()
            return
        }
        let scrollable = reportsWheel ? 0 : Double(grid.historyTotal)
        scrollbar.visibleRows = Double(layout.viewport.rows)
        scrollbar.scrollable = scrollable
        scrollbar.offset = Double(grid.scrollOffset)
        if grid.scrollOffset != lastScrollOffset {
            lastScrollOffset = grid.scrollOffset
            scrollbar.reveal()
            syncBlink()
            if grid.scrollOffset == 0 { lastCursorRow = nil }
        }
    }

    private var lastScrollOffset = 0

    // MARK: Links

    private func updateLinkHover(at windowLocation: NSPoint?, flags: NSEvent.ModifierFlags) {
        guard flags.contains(.command), let windowLocation else { return setLink(nil) }
        let location = convert(windowLocation, from: nil)
        guard bounds.contains(location) else { return setLink(nil) }
        guard let candidate = linkCandidate(at: location), let target = linkTarget(for: candidate) else {
            return setLink(nil)
        }
        setLink(candidate, preview: candidate.isHyperlink ? TerminalLinkPreview.text(for: target) : nil)
    }

    private func setLink(_ candidate: TerminalLinkCandidate?, preview: String? = nil) {
        guard candidate != link else { return }
        for old in [link, candidate].compactMap({ $0 }) { invalidateContentRow(old.row) }
        link = candidate
        // An OSC 8 hyperlink shows where it really goes, since its text
        // is whatever the program printed.
        toolTip = preview
        if candidate != nil { NSCursor.pointingHand.set() } else { NSCursor.iBeam.set() }
    }

    private func invalidateContentRow(_ row: Int) {
        guard let grid else { return }
        let visible = row + grid.scrollOffset
        if visible >= 0, visible < Int(layout.viewport.rows) { setNeedsDisplay(layout.rowRect(visible)) }
    }

    /// The link under a point: an OSC 8 hyperlink, a URL or a path.
    public func linkCandidate(at location: CGPoint) -> TerminalLinkCandidate? {
        guard let grid, layout.grid.contains(location), let point = point(at: location) else { return nil }
        let runs = grid.contentRow(grid.history.count + point.row) ?? []
        let links = point.row >= 0 ? grid.links.row(UInt16(point.row), size: grid.size) : []
        return TerminalLinkDetector.detect(runs: runs, row: point.row, column: point.column, links: links)
    }

    func linkTarget(for candidate: TerminalLinkCandidate) -> TerminalLinkTarget? {
        let remote = host?.isRemote ?? false
        let target = TerminalLinkDetector.target(
            for: candidate.text, directory: host?.linkDirectory, home: remote ? nil : NSHomeDirectory(),
            exists: remote ? nil : { FileManager.default.fileExists(atPath: $0) })
        if remote, case .file(let path, _, _)? = target, !Self.looksLikePath(candidate.text) || path.isEmpty {
            return nil
        }
        return target
    }

    static func looksLikePath(_ text: String) -> Bool {
        if text.hasPrefix("/") || text.hasPrefix("~/") || text.hasPrefix("./") || text.hasPrefix("../")
            || text.lowercased().hasPrefix("file://") { return true }
        let path = TerminalLinkDetector.location(text).0
        guard let dot = path.lastIndex(of: "."), dot != path.startIndex else { return false }
        let ext = path[path.index(after: dot)...]
        return path.contains("/") && !ext.isEmpty && ext.count <= 8 && ext.allSatisfy { $0.isLetter || $0.isNumber }
    }

    /// Opens the link under a point; returns whether there was one.
    @discardableResult
    public func openLink(at location: CGPoint) -> Bool {
        guard let candidate = linkCandidate(at: location), let target = linkTarget(for: candidate) else { return false }
        switch target {
        case .url(let url):
            delegate?.terminalView(self, openURL: url)
        case .file(let path, let line, let column):
            if host?.isRemote ?? false {
                delegate?.terminalView(self, openRemoteFile: path, line: line, column: column)
            } else {
                delegate?.terminalView(self, openFile: path, line: line, column: column)
            }
        }
        return true
    }

    // MARK: Menus and accessibility

    @objc public func copy(_ sender: Any?) { perform(.copy) }
    @objc public func paste(_ sender: Any?) { perform(.paste) }
    @objc public override func selectAll(_ sender: Any?) { perform(.selectAll) }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copy(_:)): return selection != nil
        case #selector(paste(_:)): return host?.isLive ?? false
        case #selector(selectAll(_:)): return grid != nil
        default: return true
        }
    }

    public override func accessibilityValue() -> Any? {
        grid?.screenText(lines: Int(layout.viewport.rows))
    }

    private static func union(_ lhs: TerminalSelection, _ rhs: TerminalSelection) -> TerminalSelection {
        if rhs.start < lhs.start {
            return TerminalSelection(anchor: lhs.end, head: rhs.start)
        }
        return TerminalSelection(anchor: lhs.start, head: max(lhs.end, rhs.end))
    }
}

/// What identifies a grid's images and placements without comparing pixels.
private struct GraphicsIdentity: Equatable {
    var images: [UInt64]
    var placements: [GraphicPlacement]

    init(_ graphics: Graphics) {
        images = graphics.images.map { UInt64($0.id) << 32 ^ $0.generation }
        placements = graphics.placements
    }
}
