import AppKit
import ScreenCaptureKit
import SwiftUI
import TabApp
import TabCore
import TabProtocol

/// Principal class loaded dynamically from the plugin's bundle.
@objc(TabQuickRailPluginFactory)
@MainActor
public final class QuickRailPluginFactory: TabPluginFactory {
    public required init() {
        super.init()
    }

    public override func makePlugin() -> any TabPlugin {
        QuickRailPlugin()
    }
}

/// A glass rail on the edge of every screen to get back to any tab from
/// another app, worked mostly by hovering. Resting the pointer on the rail
/// opens the quick sidebar, Tab's sidebar cards as the sidebar draws them;
/// resting on a card shows its tab beside it, every pane live in its split
/// layout. A click in a pane types into it there; a click on a card opens
/// it in Tab. Moving the pointer away closes everything. It shows only
/// while you are in another app: in Tab the sidebar already does this.
@MainActor
public final class QuickRailPlugin: TabPlugin {
    public let id: PluginId = .quickRail
    public private(set) var config = QuickRailConfig()

    private var context: PluginContext?
    private let status = QuickRailStatus()
    private var cards: [PluginCardSummary] = []
    private var rails: [(screen: NSScreen, panel: QuickRailPanel, view: QuickRailView)] = []
    private var sidebarPanel: QuickRailPanel?
    private let sidebarView = QuickRailSidebarView()
    private var sidebarScreen: NSScreen?
    private var previewPanel: QuickRailPanel?
    private let previewView = QuickRailPreviewView()
    /// A click in the preview keeps it open when the pointer leaves, until a
    /// click outside or the close button.
    private var pinned = false
    /// Opened from the keyboard or to pick a screenshot's agent: it stays
    /// until Esc, a choice or a click outside, wherever the pointer goes.
    private var heldOpen = false
    /// The card the pointer rests on, shown once it stays there a moment.
    private var pendingPreview: DispatchWorkItem?
    private var pendingTarget: SidebarListing.Target?
    private var pendingCollapse: DispatchWorkItem?
    /// A screenshot waiting for the person to pick its agent.
    private var pendingScreenshot: URL?
    private let picker = QuickRailRegionPicker()
    private var capturing = false
    private let listShortcut = GlobalShortcut()
    private let captureShortcut = GlobalShortcut()
    private var armedShortcuts: (KeyChord?, KeyChord?)?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var monitors: [Any] = []

    private static let positionKey = "QuickRail.position"
    /// Where the rail's center sits along the edge, from 0 (bottom) to 1 (top).
    private var position: CGFloat {
        get {
            let saved = UserDefaults.standard.object(forKey: Self.positionKey) as? Double ?? 0.5
            return CGFloat(saved.isFinite ? min(max(saved, 0), 1) : 0.5)
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: Self.positionKey) }
    }

    /// Whether the rail shows: only while another app is active.
    private var railVisible: Bool { !NSApp.isActive }
    private var expanded: Bool { sidebarPanel?.isVisible == true }

    public init() {}

    public func activate(context: PluginContext) {
        self.context = context
        config = QuickRailConfig.current(in: context.model.settings)
        configureSidebar()
        configurePreview()
        context.registerSettingsView { [weak self] store in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(QuickRailSettingsView(store: store, config: QuickRailConfig.current(in: store.settings), status: status))
        }
        context.onSettingsChanged { [weak self] settings in
            self?.apply(QuickRailConfig.current(in: settings))
        }
        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in
            self?.collapse()
            self?.rebuildRails()
        }
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification) { [weak self] in
            self?.rebuildRails()
        }
        observe(NotificationCenter.default, NSApplication.didBecomeActiveNotification) { [weak self] in
            self?.tabBecameActive()
        }
        observe(NotificationCenter.default, NSApplication.didResignActiveNotification) { [weak self] in
            self?.showRails()
        }
        rebuildRails()
        armShortcuts()
        context.onCardsChanged { [weak self] cards in
            self?.cardsChanged(cards)
        }
        do {
            try QuickRailCapture.removeExpired()
        } catch {
            Log.app.warning("Rail couldn't remove old screenshots: \(error.localizedDescription)")
        }
    }

    public func deactivate() {
        for (center, observer) in observers { center.removeObserver(observer) }
        observers.removeAll()
        listShortcut.unregister()
        captureShortcut.unregister()
        armedShortcuts = nil
        picker.cancel()
        collapse()
        for rail in rails {
            rail.panel.orderOut(nil)
            rail.panel.close()
        }
        rails = []
        sidebarPanel?.close()
        sidebarPanel = nil
        previewPanel?.close()
        previewPanel = nil
        context = nil
    }

    // MARK: Configuration

    private func apply(_ next: QuickRailConfig) {
        guard next != config else { return }
        let railChanged = next.edge != config.edge || next.showsIdle != config.showsIdle
        config = next
        if railChanged {
            collapse()
            rebuildRails()
        }
        armShortcuts()
    }

    private func armShortcuts() {
        let wanted = (config.listShortcut, config.captureShortcut)
        if let armed = armedShortcuts, armed.0 == wanted.0, armed.1 == wanted.1 { return }
        armedShortcuts = wanted
        listShortcut.unregister()
        captureShortcut.unregister()
        status.listShortcutProblem = config.listShortcut.flatMap { chord in
            listShortcut.register(chord) { [weak self] in self?.toggleFromShortcut() }
        }
        status.captureShortcutProblem = config.captureShortcut.flatMap { chord in
            captureShortcut.register(chord) { [weak self] in self?.startCapture(target: nil) }
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping @MainActor () -> Void) {
        let observer = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { handler() }
        }
        observers.append((center, observer))
    }

    // MARK: Being in Tab

    /// In Tab the sidebar already shows every tab: everything steps aside
    /// and borrowed panes go back to their cards.
    private func tabBecameActive() {
        status.refreshPermissions()
        picker.cancel()
        collapse()
        for rail in rails { rail.panel.orderOut(nil) }
    }

    private func showRails() {
        guard railVisible, !expanded else { return }
        layoutRails()
        for rail in rails { rail.panel.orderFrontRegardless() }
    }

    // MARK: Cards

    private var railCards: [PluginCardSummary] {
        config.showsIdle ? cards : cards.filter { $0.status != .idle }
    }

    private func cardsChanged(_ next: [PluginCardSummary]) {
        cards = next
        layoutRails()
        if expanded {
            sidebarView.update(cards, mode: sidebarView.mode)
            positionSidebar()
        }
        if let shown = previewView.card {
            if let card = cards.first(where: { $0.target == shown.target }) {
                previewView.show(card)
            } else {
                hidePreview()
            }
        }
    }

    // MARK: Rails

    private func rebuildRails() {
        for rail in rails {
            rail.panel.orderOut(nil)
            rail.panel.close()
        }
        rails = NSScreen.screens.map { screen in
            let panel = QuickRailPanel(frame: .zero, keyable: false)
            panel.hasShadow = false
            let view = QuickRailView(frame: .zero)
            view.theme = context?.model.theme ?? .shared
            view.onHover = { [weak self] item in self?.railHovered(item, screen: screen) }
            view.onActivate = { [weak self] item in self?.railClicked(item, screen: screen) }
            view.onMove = { [weak self] center in self?.moveRails(center: center, screen: screen) }
            panel.contentView = view
            return (screen, panel, view)
        }
        layoutRails()
        if railVisible, !expanded {
            for rail in rails { rail.panel.orderFrontRegardless() }
        }
    }

    private func layoutRails() {
        let shown = railCards
        for rail in rails {
            rail.view.update(shown)
            rail.panel.setFrame(railFrame(on: rail.screen, cards: shown.count), display: rail.panel.isVisible)
        }
    }

    private func railFrame(on screen: NSScreen, cards: Int) -> CGRect {
        let visible = screen.visibleFrame
        let width = QuickRailView.width + 2 * QuickRailView.margin
        let height = QuickRailView.height(cards: cards)
        let x = config.edge == .right ? visible.maxX - width : visible.minX
        let center = visible.minY + position * visible.height
        let y = min(max(center - height / 2, visible.minY), visible.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Drags every screen's rail together, keeping the same place along the edge.
    private func moveRails(center: CGFloat, screen: NSScreen) {
        let visible = screen.visibleFrame
        guard visible.height > 0 else { return }
        position = min(max((center - visible.minY) / visible.height, 0), 1)
        layoutRails()
    }

    private func railHovered(_ item: QuickRailItem, screen: NSScreen) {
        switch item {
        case .card(let target):
            expand(mode: .browse, screen: screen, key: false)
            if let card = cards.first(where: { $0.target == target }) { schedulePreview(card, delay: 0) }
        case .more:
            expand(mode: .browse, screen: screen, key: false)
        case .capture:
            break
        }
    }

    private func railClicked(_ item: QuickRailItem, screen: NSScreen) {
        switch item {
        case .card(let target):
            guard let card = cards.first(where: { $0.target == target }) else { return }
            reveal(card)
        case .more:
            expand(mode: .browse, screen: screen, key: true)
        case .capture:
            startCapture(target: nil)
        }
    }

    private var currentScreen: NSScreen {
        if let sidebarScreen, expanded { return sidebarScreen }
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    // MARK: Quick sidebar

    private func configureSidebar() {
        sidebarView.onHover = { [weak self] card in
            guard let self, self.sidebarView.mode == .browse, let card else { return }
            self.schedulePreview(card, delay: 0)
        }
        sidebarView.onOpen = { [weak self] card in
            guard let self else { return }
            if self.sidebarView.mode == .pick {
                guard let agent = QuickRailStyle.agent(of: card) else { NSSound.beep(); return }
                self.pick(agent.pane)
            } else {
                self.reveal(card)
            }
        }
        sidebarView.onOpenPane = { [weak self] pane, card in
            guard let self else { return }
            if self.sidebarView.mode == .pick {
                let agent = card.panes.first { $0.pane == pane && $0.isNativeAgent } ?? QuickRailStyle.agent(of: card)
                guard let agent else { NSSound.beep(); return }
                self.pick(agent.pane)
            } else {
                self.revealPane(pane)
            }
        }
        sidebarView.onCancel = { [weak self] in self?.collapse() }
    }

    /// From another app, the shortcut opens the quick sidebar with the
    /// keyboard; in Tab it does nothing, since the sidebar is right there.
    private func toggleFromShortcut() {
        guard railVisible else { return }
        if expanded {
            collapse()
        } else {
            expand(mode: .browse, screen: currentScreen, key: true)
        }
    }

    /// Opens the quick sidebar on `screen`'s rail, in place of the rail.
    /// `key` gives it the keyboard, for the shortcut and picking.
    private func expand(mode: QuickRailSidebarView.Mode, screen: NSScreen, key: Bool) {
        let panel = sidebarPanel ?? {
            let panel = QuickRailPanel(frame: .zero, keyable: true)
            panel.contentView = sidebarView
            sidebarPanel = panel
            return panel
        }()
        if mode != sidebarView.mode || !panel.isVisible { hidePreview() }
        sidebarScreen = screen
        sidebarView.theme = context?.model.theme ?? .shared
        sidebarView.update(cards, mode: mode)
        positionSidebar()
        heldOpen = heldOpen || key
        if key {
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(sidebarView)
        } else {
            panel.orderFrontRegardless()
        }
        for rail in rails { rail.panel.orderOut(nil) }
        installMonitors()
    }

    private func positionSidebar() {
        guard let panel = sidebarPanel, let screen = sidebarScreen else { return }
        let visible = screen.visibleFrame
        let anchor = rails.first { $0.screen == screen }?.panel.frame ?? railFrame(on: screen, cards: railCards.count)
        let height = min(sidebarView.preferredHeight, visible.height - 2 * QuickRailView.margin)
        let width = QuickRailSidebarView.width
        let x = config.edge == .right ? visible.maxX - QuickRailView.margin - width : visible.minX + QuickRailView.margin
        let y = min(max(anchor.midY - height / 2, visible.minY + QuickRailView.margin), visible.maxY - QuickRailView.margin - height)
        let frame = CGRect(x: x, y: y, width: width, height: height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    /// Everything goes back: the preview hands its panes to Tab, the quick
    /// sidebar closes and the rail returns.
    private func collapse() {
        pendingCollapse?.cancel()
        pendingCollapse = nil
        removeMonitors()
        heldOpen = false
        hidePreview()
        if let sidebarPanel, sidebarPanel.isVisible {
            sidebarPanel.orderOut(nil)
            sidebarView.highlight(nil)
            if sidebarView.mode == .pick { pendingScreenshot = nil }
        }
        showRails()
    }

    private func reveal(_ card: PluginCardSummary) {
        collapse()
        context?.revealCard(card.target)
    }

    private func revealPane(_ pane: PaneId) {
        collapse()
        context?.revealPane(pane)
    }

    // MARK: Preview

    private func configurePreview() {
        previewView.borrow = { [weak self] pane in self?.context?.floatPane(pane) }
        previewView.onReveal = { [weak self] card in self?.reveal(card) }
        previewView.onRevealPane = { [weak self] pane in self?.revealPane(pane) }
        previewView.onCapture = { [weak self] agent in self?.startCapture(target: agent.pane) }
        previewView.onClose = { [weak self] in self?.collapse() }
    }

    /// Shows `card` once the pointer has rested on it for `delay`, so cards
    /// passed over on the way elsewhere don't flash by.
    private func schedulePreview(_ card: PluginCardSummary, delay: TimeInterval) {
        if pendingPreview != nil, pendingTarget == card.target { return }
        pendingPreview?.cancel()
        pendingPreview = nil
        guard card.target != previewView.card?.target || previewPanel?.isVisible != true else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pendingPreview = nil
                self?.showPreview(card)
            }
        }
        pendingPreview = work
        pendingTarget = card.target
        if delay <= 0 {
            work.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func showPreview(_ card: PluginCardSummary) {
        guard expanded, let screen = sidebarScreen, let sidebarPanel else { return }
        let current = cards.first { $0.target == card.target } ?? card
        sidebarView.highlight(current.target)
        if previewView.card?.target != current.target {
            pinned = false
            previewView.clear()
        }
        let panel = previewPanel ?? {
            let panel = QuickRailPanel(frame: .zero, keyable: true)
            panel.contentView = previewView
            previewPanel = panel
            return panel
        }()
        previewView.theme = context?.model.theme ?? .shared
        let visible = screen.visibleFrame
        let gap: CGFloat = 8
        let room = CGSize(width: visible.width - sidebarPanel.frame.width - 2 * QuickRailView.margin - gap - 16,
                          height: visible.height - 2 * QuickRailView.margin)
        let size = QuickRailPreviewView.size(for: current, room: room)
        let anchor = sidebarView.screenFrame(of: current.target) ?? sidebarPanel.frame
        let x = config.edge == .right ? sidebarPanel.frame.minX - gap - size.width : sidebarPanel.frame.maxX + gap
        let y = min(max(anchor.midY - size.height / 2, visible.minY + QuickRailView.margin), visible.maxY - QuickRailView.margin - size.height)
        // Sized before the panes arrive, so they lay out once, at their size.
        panel.setFrame(CGRect(x: x, y: y, width: size.width, height: size.height), display: false)
        previewView.show(current)
        previewView.layoutSubtreeIfNeeded()
        panel.orderFrontRegardless()
    }

    private func hidePreview() {
        pendingPreview?.cancel()
        pendingPreview = nil
        pinned = false
        previewView.clear()
        previewPanel?.orderOut(nil)
    }

    // MARK: Pointer

    /// While open, every pointer move checks whether it is still over the
    /// rail's panels: leaving them closes everything a moment later, unless
    /// a click pinned the preview. A click in another app always closes.
    private func installMonitors() {
        guard monitors.isEmpty else { return }
        if let moved = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMoved() }
        }) {
            monitors.append(moved)
        }
        if let clicked = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.collapse() }
        }) {
            monitors.append(clicked)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            MainActor.assumeIsolated { self?.localEvent(event) }
            return event
        }) {
            monitors.append(local)
        }
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }

    private func localEvent(_ event: NSEvent) {
        guard event.type != .mouseMoved else { return pointerMoved() }
        let window = event.window
        if let previewPanel, window === previewPanel {
            // A click in a pane pins the preview and gives it the keyboard
            // before the pane sees the click, without making Tab active.
            pinned = true
            pendingPreview?.cancel()
            pendingPreview = nil
            if !previewPanel.isKeyWindow { previewPanel.makeKey() }
        } else if window !== sidebarPanel, !rails.contains(where: { $0.panel === window }) {
            collapse()
        }
    }

    private func pointerMoved() {
        guard expanded else { return }
        let pointer = NSEvent.mouseLocation
        if let sidebarPanel, sidebarPanel.frame.contains(pointer) {
            // Resting on a card shows it; passing over one doesn't.
            if sidebarView.mode == .browse, let card = sidebarView.card(atScreen: pointer) {
                schedulePreview(card, delay: previewPanel?.isVisible == true ? 0.14 : 0.06)
            }
        } else {
            // On the way into the preview, a card passed over isn't shown.
            pendingPreview?.cancel()
            pendingPreview = nil
        }
        if isOverPanels(pointer) {
            pendingCollapse?.cancel()
            pendingCollapse = nil
            return
        }
        guard !pinned, !heldOpen, pendingCollapse == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingCollapse = nil
                if !self.pinned, !self.heldOpen, !self.isOverPanels(NSEvent.mouseLocation) { self.collapse() }
            }
        }
        pendingCollapse = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// Whether `point` is over the quick sidebar, the preview or the gap
    /// between them, with a little slack around each.
    private func isOverPanels(_ point: CGPoint) -> Bool {
        guard let sidebar = sidebarPanel?.frame else { return false }
        var areas = [sidebar.insetBy(dx: -10, dy: -10)]
        if let previewPanel, previewPanel.isVisible {
            let preview = previewPanel.frame
            areas.append(preview.insetBy(dx: -10, dy: -10))
            let left = preview.maxX <= sidebar.minX ? preview.maxX : sidebar.maxX
            let right = preview.maxX <= sidebar.minX ? sidebar.minX : preview.minX
            let bottom = min(sidebar.minY, preview.minY)
            areas.append(CGRect(x: left - 1, y: bottom, width: max(right - left, 0) + 2, height: max(sidebar.maxY, preview.maxY) - bottom))
        }
        return areas.contains { $0.contains(point) }
    }

    // MARK: Screenshots

    /// Lets the person pick an area, captures it and adds it to `target`'s
    /// draft, or asks which agent gets it when there is no target.
    private func startCapture(target: PaneId?) {
        guard railVisible, !capturing, !picker.isPicking, let context else { return }
        guard CGPreflightScreenCaptureAccess() else {
            if !CGRequestScreenCaptureAccess() { PrivacyPermission.openSettings("Privacy_ScreenCapture") }
            status.refreshPermissions()
            return
        }
        collapse()
        picker.pick(theme: context.model.theme) { [weak self] selection in
            guard let self, let selection else { return }
            self.capture(selection, target: target)
        }
    }

    private func capture(_ selection: QuickRailSelection, target: PaneId?) {
        capturing = true
        var excluded = Set(rails.map(\.panel.windowNumber))
        for panel in [sidebarPanel, previewPanel].compactMap({ $0 }) { excluded.insert(panel.windowNumber) }
        excluded.formUnion(picker.windowNumbers)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.capturing = false }
            do {
                let url = try await QuickRailCapture.capture(screen: selection.screen, rect: selection.rect, excluding: excluded)
                self.status.screenRecordingAllowed = true
                if let target, self.card(holding: target)?.panes.first(where: { $0.pane == target })?.isNativeAgent == true {
                    self.send(url, to: target, screen: selection.screen)
                } else {
                    self.pendingScreenshot = url
                    self.expand(mode: .pick, screen: selection.screen, key: true)
                }
            } catch {
                self.report(error)
            }
        }
    }

    private func card(holding pane: PaneId) -> PluginCardSummary? {
        cards.first { $0.panes.contains { $0.pane == pane } }
    }

    private func pick(_ agent: PaneId) {
        guard let url = pendingScreenshot else { return }
        let screen = currentScreen
        pendingScreenshot = nil
        send(url, to: agent, screen: screen)
    }

    /// Adds the screenshot to the agent's draft and shows its tab, pinned,
    /// with the keyboard in its composer, ready to say what to do with it.
    private func send(_ url: URL, to pane: PaneId, screen: NSScreen) {
        guard let context, let card = card(holding: pane) else { return }
        if !context.attachFiles([url], toAgent: pane) { NSSound.beep() }
        expand(mode: .browse, screen: screen, key: false)
        showPreview(card)
        pinned = true
        previewPanel?.makeKeyAndOrderFront(nil)
        previewView.focus(pane)
    }

    private func report(_ error: Error) {
        let failure = error as NSError
        if failure.domain == SCStreamErrorDomain && failure.code == SCStreamError.Code.userDeclined.rawValue {
            status.screenRecordingAllowed = false
            PrivacyPermission.openSettings("Privacy_ScreenCapture")
            return
        }
        Log.app.error("Rail capture failed: \(error.localizedDescription)")
        NSSound.beep()
    }
}
