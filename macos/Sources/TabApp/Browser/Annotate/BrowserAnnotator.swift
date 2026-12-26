import AppKit
import TabClient
import WebKit

/// An agent that can take notes.
public struct BrowserAnnotationTarget: Equatable, Sendable {
    public var pane: String
    public var title: String
    /// The repository or project it works in.
    public var place: String
    /// Whether it is in the browser's own tab.
    public var isNear: Bool
}

/// A drawing on its way to an agent.
public struct BrowserAnnotationPicture: Equatable, Sendable {
    public var name: String
    public var mimeType: String
    public var data: Data
}

/// Annotate for one browser pane: choosing elements, writing notes on them,
/// drawing over the page, and handing it all to an agent.
@MainActor
final class BrowserAnnotator: NSObject, NSPopoverDelegate {
    enum Tool: Int { case annotate, grab, draw }

    private weak var pane: BrowserPaneController?
    private(set) lazy var store = makeStore()
    /// Annotate or Draw; the pane runs Grab itself.
    private var ownTool: Tool?
    var tool: Tool? { pane?.selectingElement == true ? .grab : ownTool }

    private let panel = BrowserAnnotatePanel()
    private weak var content: NSView?
    /// The picture being drawn on, kept while another tool is in use.
    private(set) var canvas: BrowserDrawView?
    private(set) var editor: BrowserNoteEditor?
    private var popover: NSPopover?
    /// The panel was closed with notes left in it.
    private var panelDismissed = false
    private var sending = false
    private var capturing = false
    /// The note being saved, whose element is the one last chosen.
    private var bindNext: String?

    init(pane: BrowserPaneController) {
        self.pane = pane
        super.init()
    }

    private func makeStore() -> BrowserAnnotationStore {
        let root = pane?.host?.browserProfiles.root ?? FileManager.default.temporaryDirectory
        let store = BrowserAnnotationStore(folder: BrowserAnnotationStore.folder(root: root, pane: pane?.tabId ?? UUID().uuidString))
        store.onChange = { [weak self] in
            guard let self else { return }
            showMarkers(bind: bindNext)
            bindNext = nil
            refresh()
        }
        store.onError = { [weak self] error in self?.toast("Your notes couldn’t be saved: \(error.localizedDescription)", isError: true) }
        return store
    }

    // MARK: Pane

    var isAvailable: Bool { pane.map { !$0.isBlank && $0.page.error == nil && $0.webView != nil } ?? false }

    private var accent: String { BrowserPaneController.hex(pane?.host?.theme.accent ?? .controlAccentColor) }
    private var pageAddress: String { BrowserPageText.address(pane?.page.url ?? "") }

    func install(in content: NSView) {
        self.content = content
        panel.theme = pane?.host?.theme ?? .shared
        panel.isHidden = true
        content.addSubview(panel)
        let width = panel.widthAnchor.constraint(equalToConstant: 500)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            panel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            panel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            panel.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 8),
            width,
        ])
        panel.tools.onChange = { [weak self] index in Tool(rawValue: index).map { self?.select($0) } }
        panel.close.onPress = { [weak self] in
            self?.exit()
            self?.panelDismissed = true
            self?.refresh()
        }
        panel.onEdit = { [weak self] id, row in self?.edit(id, from: row) }
        panel.onRemove = { [weak self] id in self?.store.remove(id) }
        panel.ink.onChange = { [weak self] ink in self?.canvas?.ink = ink }
        panel.drawTools.onChange = { [weak self] index in
            guard let self, let canvas else { return }
            canvas.tool = BrowserDrawing.Tool(rawValue: index) ?? .pen
            canvas.window?.invalidateCursorRects(for: canvas)
        }
        panel.undo.onPress = { [weak self] in self?.canvas?.undo() }
        for (button, action) in [(panel.clear, #selector(clearNotes)), (panel.copyNotes, #selector(copyNotes)), (panel.send, #selector(chooseAgent)),
                                 (panel.copyDrawing, #selector(copyDrawing)), (panel.addDrawing, #selector(addDrawing))] {
            button.target = self
            button.action = action
        }
    }

    func listen(_ configuration: WKWebViewConfiguration) {
        configuration.userContentController.add(MessageHandler(self), contentWorld: BrowserPaneController.pickerWorld,
                                                name: BrowserAnnotateScripts.handler)
    }

    func pageLoaded() {
        showMarkers()
        if ownTool == .annotate { startPicking() }
    }

    /// The page moved within itself, or a load began.
    func addressChanged() {
        showMarkers()
        refresh()
    }

    func pageClosed() {
        closeEditor()
        ownTool = nil
        canvas?.removeFromSuperview()
        canvas = nil
    }

    func refresh() {
        guard content != nil else { return }
        let waiting = store.notes
        let visible = isAvailable && (tool != nil || !waiting.isEmpty && !panelDismissed)
        panel.isHidden = !visible
        canvas?.isHidden = tool != .draw
        guard visible else { return }
        panel.update(tool: tool, rows: waiting.enumerated().map {
            .init(id: $1.id, number: $0 + 1, label: $1.label, note: $1.note)
        }, canDraw: canvas?.hasMarks == true, sending: sending)
    }

    /// Whether notes, or a drawing not yet among them, wait to be sent.
    var hasUnsent: Bool { !store.notes.isEmpty || canvas?.hasMarks == true }

    /// Runs `body` with the markers and outline out of the page's pictures.
    func withoutMarkers<T>(_ body: () async throws -> T) async rethrows -> T {
        guard let webView = pane?.webView, ownTool == .annotate || !store.notes.isEmpty else { return try await body() }
        func hide(_ hidden: Bool) async {
            _ = try? await BrowserPage.run(BrowserAnnotateScripts.hide(hidden), in: webView, timeout: 2, world: BrowserPaneController.pickerWorld)
        }
        await hide(true)
        do {
            let result = try await body()
            await hide(false)
            return result
        } catch {
            await hide(false)
            throw error
        }
    }

    // MARK: Tools

    /// Starts Annotate, or leaves whichever tool is in use.
    @discardableResult
    func toggle() -> Bool {
        if exit() { return true }
        guard isAvailable else { return false }
        select(.annotate)
        return true
    }

    func select(_ next: Tool) {
        guard let pane, isAvailable, next != tool else { return refresh() }
        leave()
        panelDismissed = false
        switch next {
        case .annotate:
            ownTool = .annotate
            startPicking()
            pane.focusPage()
        case .grab:
            pane.toggleElementPicker()
            pane.focusPage()
        case .draw: startDrawing()
        }
        pane.annotatorChanged()
    }

    /// Leaves the tool in use; false when none is. Notes and an unfinished
    /// drawing stay.
    @discardableResult
    func exit() -> Bool {
        guard tool != nil else { return false }
        leave()
        pane?.annotatorChanged()
        pane?.focusPage()
        return true
    }

    private func leave() {
        commitEditor()
        if tool == .grab { pane?.cancelElementPicker() }
        if ownTool == .annotate { run(BrowserAnnotateScripts.stop) }
        ownTool = nil
    }

    /// A, G and D switch tools while one is in use, and Escape leaves.
    func handleKey(_ event: NSEvent) -> Bool {
        guard tool != nil, event.modifierFlags.isDisjoint(with: [.command, .option, .control]) else { return false }
        if event.keyCode == 53 { return exit() }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "a": select(.annotate)
        case "g": select(.grab)
        case "d": select(.draw)
        default: return false
        }
        return true
    }

    func showMenu(from button: NSView) {
        let menu = NSMenu()
        for (title, key, choice) in [("Annotate", "a", Tool.annotate), ("Grab Element", "g", .grab), ("Draw on Screenshot", "d", .draw)] {
            let item = BrowserMenuItem(title) { [weak self] in self?.tool == choice ? _ = self?.exit() : self?.select(choice) }
            item.state = tool == choice ? .on : .off
            item.toolTip = "\(key.uppercased()) while annotating"
            menu.addItem(item)
        }
        if !store.notes.isEmpty {
            menu.addItem(.separator())
            menu.addItem(BrowserMenuItem("Show Notes (\(store.notes.count))") { [weak self] in
                self?.panelDismissed = false
                self?.refresh()
            })
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    // MARK: Notes

    private func startPicking() { run(BrowserAnnotateScripts.start(accent: accent)) }

    private func run(_ script: String) {
        guard let webView = pane?.webView else { return }
        Task { _ = try? await BrowserPage.run(script, in: webView, timeout: 5, world: BrowserPaneController.pickerWorld) }
    }

    /// Marks this page's notes on their elements; `bind` names one just made
    /// on the element last chosen.
    private func showMarkers(bind: String? = nil) {
        guard isAvailable || store.notes.isEmpty else { return }
        let address = pageAddress
        let marked = store.notes.enumerated().compactMap { index, note -> (id: String, number: Int, selector: String)? in
            guard note.url == address, let element = note.element else { return nil }
            return (note.id, index + 1, element.selector)
        }
        run(BrowserAnnotateScripts.markers(marked, bind: bind, accent: accent))
    }

    fileprivate func received(_ message: JSONValue) {
        switch message["type"]?.string {
        case "pick":
            guard ownTool == .annotate, let element = message["element"] else { return }
            let point = CGPoint(x: message["point"]?["x"]?.number ?? 0, y: message["point"]?["y"]?.number ?? 0)
            Task { await picked(element, at: point) }
        case "marker":
            guard let id = message["id"]?.string, let note = store.notes.first(where: { $0.id == id }), let bounds = message["bounds"] else { return }
            commitEditor()
            edit(note, at: pageRect(bounds))
        default: break
        }
    }

    private func picked(_ described: JSONValue, at point: CGPoint) async {
        guard let pane, let webView = pane.webView else { return }
        // A note being written on another element is kept, not lost to the click.
        commitEditor()
        let address = pageAddress
        let source = try? await BrowserPage.run(BrowserAnnotateScripts.sourceAt(x: point.x, y: point.y), in: webView, timeout: 1)
        guard ownTool == .annotate, address == pageAddress, let element = BrowserElementContext(described, source: source) else { return }
        if let refusal = store.refusal() {
            toast(refusal, isError: true)
            run(BrowserAnnotateScripts.release)
            return
        }
        var note = BrowserAnnotation(url: address, note: "")
        note.element = element
        open(label: element.label, text: "", isNew: true, at: pageRect(described["bounds"]), in: webView) { [weak self] text in
            guard let self else { return }
            note.note = text
            bindNext = note.id
            store.add(note)
        }
    }

    private func edit(_ id: String, from row: NSView) {
        guard let note = store.notes.first(where: { $0.id == id }) else { return }
        commitEditor()
        open(label: note.label, text: note.note, isNew: false, at: row.convert(row.bounds, to: panel), in: panel) { [weak self] text in
            self?.store.update(id, note: text)
        }
    }

    private func edit(_ note: BrowserAnnotation, at rect: NSRect) {
        guard let webView = pane?.webView else { return }
        open(label: note.label, text: note.note, isNew: false, at: rect, in: webView) { [weak self] text in
            self?.store.update(note.id, note: text)
        }
    }

    /// A rectangle the page gave in CSS pixels, in the page view's points,
    /// kept inside it so a popover can point at it.
    private func pageRect(_ bounds: JSONValue?) -> NSRect {
        guard let pane, let webView = pane.webView else { return .zero }
        let scale = webView.pageZoom * webView.magnification
        func side(_ key: String) -> CGFloat {
            guard let value = bounds?[key]?.number, value.isFinite else { return 0 }
            return CGFloat(min(max(value, -100_000), 100_000)) * scale
        }
        var rect = NSRect(x: side("x"), y: side("y"), width: side("width"), height: side("height"))
        if !webView.isFlipped { rect.origin.y = webView.bounds.height - rect.maxY }
        let shown = rect.intersection(webView.bounds)
        return shown.isEmpty ? NSRect(x: webView.bounds.midX, y: webView.bounds.midY, width: 1, height: 1) : shown
    }

    private func open(label: String, text: String, isNew: Bool, at rect: NSRect, in view: NSView, save: @escaping (String) -> Void) {
        guard view.window != nil else { return }
        let theme = pane?.host?.theme ?? .shared
        let editor = BrowserNoteEditor(label: label, text: text, isNew: isNew, theme: theme, onSave: { [weak self] text in
            save(text)
            self?.closeEditor()
            self?.pane?.focusPage()
        }, onCancel: { [weak self] in
            self?.closeEditor()
            self?.pane?.focusPage()
        })
        let popover = NSPopover()
        // Stays while the user looks at the page; clicking another element saves it.
        popover.behavior = .applicationDefined
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.appearance = theme.nsAppearance
        popover.contentViewController = editor
        popover.delegate = self
        self.editor = editor
        self.popover = popover
        commit = save
        popover.show(relativeTo: rect, of: view, preferredEdge: view.isFlipped ? .maxY : .minY)
    }

    private var commit: ((String) -> Void)?

    /// Saves what is written in the open editor, if anything, and closes it.
    private func commitEditor() {
        guard let editor else { return }
        let text = editor.text
        if !text.isEmpty { commit?(text) }
        closeEditor()
    }

    private func closeEditor() {
        let open = popover
        popover = nil
        editor = nil
        commit = nil
        open?.delegate = nil
        open?.performClose(nil)
        if ownTool == .annotate { run(BrowserAnnotateScripts.release) }
    }

    func popoverWillClose(_ notification: Notification) { commitEditor() }

    /// The pane left the screen: what is written is kept.
    func paneHidden() { commitEditor() }

    // MARK: Drawing

    private func startDrawing() {
        guard let pane, let webView = pane.webView, let content else { return }
        if let canvas {
            if canvas.hasMarks {
                ownTool = .draw
                canvas.window?.makeFirstResponder(canvas)
                return
            }
            canvas.removeFromSuperview()
            self.canvas = nil
        }
        guard !capturing else { return }
        capturing = true
        ownTool = .draw
        let url = pageAddress
        Task {
            defer { capturing = false }
            let picture = await withoutMarkers { try? await webView.takeSnapshot(configuration: nil) }
            guard ownTool == .draw else { return }
            guard let picture, pane.webView === webView, url == pageAddress else {
                ownTool = nil
                pane.annotatorChanged()
                toast("The page couldn’t be captured to draw on. Try again once it has loaded.", isError: true)
                return
            }
            show(picture, of: url, in: content)
        }
    }

    private func show(_ picture: NSImage, of url: String, in content: NSView) {
        let canvas = BrowserDrawView(picture: picture, url: url)
        canvas.theme = pane?.host?.theme ?? .shared
        canvas.tool = BrowserDrawing.Tool(rawValue: panel.drawTools.selectedSegment) ?? .pen
        canvas.ink = BrowserDrawing.Ink(rawValue: panel.ink.indexOfSelectedItem) ?? .red
        canvas.onChange = { [weak self] in self?.refresh() }
        canvas.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        content.addSubview(canvas, positioned: .below, relativeTo: panel)
        canvas.pinEdges(to: content)
        self.canvas = canvas
        canvas.window?.makeFirstResponder(canvas)
        pane?.annotatorChanged()
    }

    private func renderDrawing() -> (data: Data, type: String)? {
        guard let canvas, canvas.hasMarks else { return nil }
        do {
            return try canvas.render()
        } catch {
            toast(error.localizedDescription, isError: true)
            return nil
        }
    }

    @objc private func copyDrawing() {
        guard let picture = renderDrawing(), let image = NSImage(data: picture.data) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        toast("Copied!")
    }

    @objc private func addDrawing() {
        guard let canvas, let picture = renderDrawing() else { return }
        do {
            _ = try store.addDrawing(picture.data, type: picture.type, url: canvas.url)
        } catch {
            toast(error.localizedDescription, isError: true)
            return
        }
        canvas.removeFromSuperview()
        self.canvas = nil
        exit()
    }

    // MARK: Delivery

    private func pictureName(_ number: Int, _ note: BrowserAnnotation) -> String? {
        note.drawing.map { BrowserAnnotationPrompt.drawingName(number, file: $0) }
    }

    @objc private func copyNotes() {
        commitEditor()
        let notes = store.notes
        guard !notes.isEmpty else { return }
        // A pasted prompt has no attachments, so it names each picture's file.
        let text = BrowserAnnotationPrompt.text(notes, details: panel.details.state == .on) { _, note in self.store.picture(of: note)?.path }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        toast("Copied!")
    }

    @objc private func clearNotes() {
        closeEditor()
        let count = store.notes.count
        guard count > 1, let window = panel.window else { return store.clear() }
        let alert = NSAlert()
        alert.messageText = "Clear \(count) notes?"
        alert.informativeText = "They haven’t been sent to an agent."
        alert.window.appearance = pane?.host?.theme.nsAppearance
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] answer in
            if answer == .alertFirstButtonReturn { self?.store.clear() }
        }
    }

    @objc private func chooseAgent() {
        commitEditor()
        guard let pane, let host = pane.host, !store.notes.isEmpty else { return }
        let menu = NSMenu()
        let targets = host.annotationTargets(for: pane)
        for (title, near) in [("In This Tab", true), ("Other Agents", false)] {
            let group = targets.filter { $0.isNear == near }
            guard !group.isEmpty else { continue }
            menu.addItem(.sectionHeader(title: title))
            for target in group {
                let item = BrowserMenuItem(target.title) { [weak self] in self?.send(to: target) }
                if !near { item.subtitle = target.place }
                menu.addItem(item)
            }
        }
        if host.canOpenAnnotationAgent(for: pane) {
            if !targets.isEmpty { menu.addItem(.separator()) }
            menu.addItem(BrowserMenuItem("New Agent") { [weak self] in self?.send(to: nil) })
        }
        if menu.items.isEmpty {
            let none = NSMenuItem(title: "No Agents Open", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: panel.send.isFlipped ? -4 : panel.send.bounds.height + 4), in: panel.send)
    }

    private func send(to target: BrowserAnnotationTarget?) {
        Task { await deliver(to: target) }
    }

    /// Hands every note to `target`, removing them only once its draft holds
    /// them. A note changed meanwhile stays.
    func deliver(to target: BrowserAnnotationTarget?) async {
        guard !sending, let pane, let host = pane.host else { return }
        let sent = store.notes
        guard !sent.isEmpty else { return }
        sending = true
        refresh()
        defer {
            sending = false
            refresh()
        }
        do {
            let pictures = try sent.enumerated().compactMap { index, note -> BrowserAnnotationPicture? in
                guard let file = store.picture(of: note), let name = pictureName(index + 1, note) else { return nil }
                return BrowserAnnotationPicture(name: name, mimeType: file.pathExtension == "jpg" ? "image/jpeg" : "image/png",
                                                data: try Data(contentsOf: file))
            }
            let text = BrowserAnnotationPrompt.text(sent, details: panel.details.state == .on) { number, note in
                self.pictureName(number, note).map { "attached as “\($0)”" }
            }
            try await host.deliverAnnotations(text, pictures: pictures, to: target, from: pane)
            store.removeDelivered(sent)
            if ownTool == .annotate {
                leave()
                pane.annotatorChanged()
            }
        } catch {
            toast("Your notes weren’t added: \(error.localizedDescription)", isError: true)
        }
    }

    /// The unsent notes for `tab browser annotations`.
    func report() -> JSONValue {
        let notes = store.notes
        let entries = notes.enumerated().map { index, note -> JSONValue in
            var object: [String: JSONValue] = [
                "number": .int(Int64(index + 1)), "id": .string(note.id), "url": .string(note.url), "note": .string(note.note),
                "created": .string(note.created.formatted(.iso8601)),
            ]
            if let picture = store.picture(of: note) { object["picture"] = .string(picture.path) }
            if let element = note.element, let data = try? JSONEncoder().encode(element),
               let value = try? JSONDecoder().decode(JSONValue.self, from: data) { object["element"] = value }
            return .object(object)
        }
        return .object([
            "text": .string(BrowserAnnotationPrompt.text(notes, details: false) { _, note in self.store.picture(of: note)?.path }),
            "notes": .array(entries),
        ])
    }

    private func toast(_ message: String, isError: Bool = false) {
        pane?.host?.showToast(message, isError: isError)
    }
}

/// Hands the overlay's messages over without keeping the annotator alive.
private final class MessageHandler: NSObject, WKScriptMessageHandler {
    private weak var annotator: BrowserAnnotator?

    init(_ annotator: BrowserAnnotator) { self.annotator = annotator }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, JSONSerialization.isValidJSONObject(message.body),
              let data = try? JSONSerialization.data(withJSONObject: message.body), data.count <= 256 * 1024,
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return }
        annotator?.received(value)
    }
}
