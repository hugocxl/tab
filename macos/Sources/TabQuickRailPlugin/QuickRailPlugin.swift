import AppKit
import ScreenCaptureKit
import SwiftUI
import TabApp
import TabCore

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

/// A rail on the edge of every screen with Tab's sidebar cards, to get back
/// to any tab or pane from another app. Agent conversations open in a
/// floating chat instead, and screenshots go to an agent without switching
/// apps. It shows only while you are in another app: when Tab is active,
/// focused or full screen, the sidebar already does this.
@MainActor
public final class QuickRailPlugin: TabPlugin {
    public let id: PluginId = .quickRail
    public private(set) var config = QuickRailConfig()

    private var context: PluginContext?
    private let status = QuickRailStatus()
    private var cards: [PluginCardSummary] = []
    private var rails: [(screen: NSScreen, panel: QuickRailPanel, view: QuickRailView)] = []
    private var listPanel: QuickRailPanel?
    private let listView = QuickRailListView()
    private var listAnchor: CGRect?
    private var chatPanel: QuickRailPanel?
    private let chatView = QuickRailChatView()
    private var chatLease: FloatingPaneLease?
    private var chatSize = QuickRailChatView.defaultSize
    /// A screenshot waiting for the person to pick its agent.
    private var pendingScreenshot: URL?
    private let picker = QuickRailRegionPicker()
    private var capturing = false
    private let listShortcut = GlobalShortcut()
    private let captureShortcut = GlobalShortcut()
    private var armedShortcuts: (KeyChord?, KeyChord?)?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var mouseMonitors: [Any] = []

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

    public init() {}

    public func activate(context: PluginContext) {
        self.context = context
        config = QuickRailConfig.current(in: context.model.settings)
        configureList()
        configureChat()
        context.registerSettingsView { [weak self] store in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(QuickRailSettingsView(store: store, config: QuickRailConfig.current(in: store.settings), status: status))
        }
        context.onSettingsChanged { [weak self] settings in
            self?.apply(QuickRailConfig.current(in: settings))
        }
        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in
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
        hideList()
        closeChat()
        for rail in rails {
            rail.panel.orderOut(nil)
            rail.panel.close()
        }
        rails = []
        listPanel?.close()
        listPanel = nil
        chatPanel?.close()
        chatPanel = nil
        context = nil
    }

    // MARK: Configuration

    private func apply(_ next: QuickRailConfig) {
        guard next != config else { return }
        let railChanged = next.edge != config.edge || next.showsIdle != config.showsIdle
        config = next
        if railChanged {
            hideList()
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
            listShortcut.register(chord) { [weak self] in self?.toggleListFromShortcut() }
        }
        status.captureShortcutProblem = config.captureShortcut.flatMap { chord in
            captureShortcut.register(chord) { [weak self] in self?.startCapture(target: self?.chatLease?.pane) }
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping @MainActor () -> Void) {
        let observer = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { handler() }
        }
        observers.append((center, observer))
    }

    // MARK: Being in Tab

    /// In Tab the sidebar already shows every tab: the rail, its list and the
    /// floating chat step aside, and the chat's pane goes back to its card.
    private func tabBecameActive() {
        status.refreshPermissions()
        picker.cancel()
        hideList()
        closeChat()
        for rail in rails { rail.panel.orderOut(nil) }
    }

    private func showRails() {
        guard railVisible else { return }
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
        if listPanel?.isVisible == true {
            listView.update(cards, mode: listView.mode)
            positionList()
        }
        if let pane = chatLease?.pane, let found = locate(pane) {
            chatView.update(found.pane, group: found.card.group)
        }
    }

    private func locate(_ pane: PaneId) -> (pane: PluginPaneSummary, card: PluginCardSummary)? {
        for card in cards {
            if let found = card.panes.first(where: { $0.pane == pane }) { return (found, card) }
        }
        return nil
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
            view.onActivate = { [weak self] item in self?.activate(item, screen: screen) }
            view.onMove = { [weak self] center in self?.moveRails(center: center, screen: screen) }
            view.onMoveEnded = { [weak self] in self?.positionList() }
            panel.contentView = view
            return (screen, panel, view)
        }
        layoutRails()
        if railVisible {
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

    private func activate(_ item: QuickRailItem, screen: NSScreen) {
        switch item {
        case .card(let target):
            guard let card = cards.first(where: { $0.target == target }) else { return }
            hideList()
            open(.card(card), screen: screen)
        case .more, .list:
            if listPanel?.isVisible == true, listView.mode == .browse {
                hideList()
            } else {
                showList(mode: .browse, screen: screen)
            }
        case .capture:
            startCapture(target: chatLease?.pane)
        }
    }

    /// An agent opens in the floating chat; any other card or pane opens in Tab.
    private func open(_ entry: QuickRailEntry, screen: NSScreen) {
        if let agent = entry.agent {
            let group: String
            switch entry {
            case .card(let card), .pane(_, let card): group = card.group
            }
            openChat(agent, group: group, screen: screen)
        } else {
            reveal(entry)
        }
    }

    private func reveal(_ entry: QuickRailEntry) {
        switch entry {
        case .card(let card):
            if let pane = chatLease?.pane, card.panes.contains(where: { $0.pane == pane }) { closeChat() }
            context?.revealCard(card.target)
        case .pane(let pane, _):
            if chatLease?.pane == pane.pane { closeChat() }
            context?.revealPane(pane.pane)
        }
    }

    // MARK: List

    private func configureList() {
        listView.onOpen = { [weak self] entry in
            guard let self else { return }
            let screen = self.currentScreen
            self.hideList()
            self.open(entry, screen: screen)
        }
        listView.onReveal = { [weak self] entry in
            self?.hideList()
            self?.reveal(entry)
        }
        listView.onCapture = { [weak self] agent in
            self?.hideList()
            self?.startCapture(target: agent.pane)
        }
        listView.onPick = { [weak self] agent in
            guard let self, let url = self.pendingScreenshot else { return }
            let screen = self.currentScreen
            self.pendingScreenshot = nil
            self.hideList()
            self.send(url, to: agent.pane, screen: screen)
        }
        listView.onCancel = { [weak self] in self?.hideList() }
    }

    private var currentScreen: NSScreen {
        if let listPanel, listPanel.isVisible, let screen = listPanel.screen { return screen }
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// From another app, the shortcut opens the list; in Tab it does nothing,
    /// since the sidebar is right there.
    private func toggleListFromShortcut() {
        guard railVisible else { return }
        if listPanel?.isVisible == true {
            hideList()
        } else {
            showList(mode: .browse, screen: currentScreen)
        }
    }

    private func showList(mode: QuickRailListView.Mode, screen: NSScreen) {
        let panel = listPanel ?? {
            let panel = QuickRailPanel(frame: .zero, keyable: true)
            panel.contentView = listView
            listPanel = panel
            return panel
        }()
        listView.theme = context?.model.theme ?? .shared
        listView.update(cards, mode: mode)
        listAnchor = rails.first { $0.screen == screen }?.panel.frame ?? railFrame(on: screen, cards: railCards.count)
        positionList()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(listView)
        installDismissMonitors()
    }

    private func positionList() {
        guard let listPanel, let anchor = listAnchor else { return }
        let size = CGSize(width: QuickRailListView.width, height: listView.preferredHeight)
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) } ?? currentScreen
        listPanel.setFrame(frame(of: size, beside: anchor, on: screen), display: true)
    }

    private func hideList() {
        removeDismissMonitors()
        guard let listPanel, listPanel.isVisible else { return }
        listPanel.orderOut(nil)
        if listView.mode == .pick { pendingScreenshot = nil }
    }

    /// Clicking anywhere outside the list, in any app, closes it.
    private func installDismissMonitors() {
        guard mouseMonitors.isEmpty else { return }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.hideList() }
        }) {
            mouseMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                let window = event.window
                let inRail = self.rails.contains { $0.panel === window }
                if window !== self.listPanel, !inRail { self.hideList() }
            }
            return event
        }) {
            mouseMonitors.append(local)
        }
    }

    private func removeDismissMonitors() {
        mouseMonitors.forEach(NSEvent.removeMonitor)
        mouseMonitors = []
    }

    /// A panel of `size` beside the rail at `anchor`, toward the screen's
    /// middle, vertically centered on the rail and kept on screen.
    private func frame(of size: CGSize, beside anchor: CGRect, on screen: NSScreen) -> CGRect {
        let visible = screen.visibleFrame
        let gap: CGFloat = 4
        let x = config.edge == .right ? anchor.minX - gap - size.width : anchor.maxX + gap
        let y = min(max(anchor.midY - size.height / 2, visible.minY + 8), visible.maxY - size.height - 8)
        return CGRect(x: min(max(x, visible.minX + 8), visible.maxX - size.width - 8), y: y, width: size.width, height: size.height)
    }

    // MARK: Chat

    private func configureChat() {
        chatView.onClose = { [weak self] in self?.closeChat() }
        chatView.onReveal = { [weak self] in
            guard let self, let pane = self.chatLease?.pane else { return }
            self.closeChat()
            self.context?.revealPane(pane)
        }
        chatView.onCapture = { [weak self] in
            guard let self, let pane = self.chatLease?.pane else { return }
            self.startCapture(target: pane)
        }
    }

    /// Shows a native agent's conversation in the floating chat.
    private func openChat(_ agent: PluginPaneSummary, group: String, screen: NSScreen) {
        guard let context else { return }
        if chatLease?.pane != agent.pane {
            endLease()
            guard let lease = context.floatPane(agent.pane) else {
                context.revealPane(agent.pane)
                return
            }
            lease.onEnd = { [weak self, weak lease] in
                guard let self, let lease, self.chatLease === lease else { return }
                self.chatLease = nil
                self.hideChatPanel()
            }
            chatLease = lease
            chatView.show(lease.view, pane: agent, group: group)
        } else {
            chatView.update(agent, group: group)
        }
        let panel = chatPanel ?? {
            let panel = QuickRailPanel(frame: .zero, keyable: true, resizable: true)
            panel.minSize = QuickRailChatView.minimumSize
            panel.contentView = chatView
            chatPanel = panel
            return panel
        }()
        chatView.theme = context.model.theme
        if !panel.isVisible {
            let anchor = rails.first { $0.screen == screen }?.panel.frame ?? railFrame(on: screen, cards: railCards.count)
            panel.setFrame(frame(of: chatSize, beside: anchor, on: screen), display: true)
        }
        panel.makeKeyAndOrderFront(nil)
        chatLease?.focusContent()
    }

    private func endLease() {
        guard let lease = chatLease else { return }
        chatLease = nil
        lease.onEnd = nil
        lease.end()
    }

    private func closeChat() {
        endLease()
        hideChatPanel()
    }

    private func hideChatPanel() {
        guard let chatPanel, chatPanel.isVisible else { return }
        chatSize = chatPanel.frame.size
        chatPanel.orderOut(nil)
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
        hideList()
        picker.pick(theme: context.model.theme) { [weak self] selection in
            guard let self, let selection else { return }
            self.capture(selection, target: target)
        }
    }

    private func capture(_ selection: QuickRailSelection, target: PaneId?) {
        capturing = true
        var excluded = Set(rails.map(\.panel.windowNumber))
        for panel in [listPanel, chatPanel].compactMap({ $0 }) { excluded.insert(panel.windowNumber) }
        excluded.formUnion(picker.windowNumbers)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.capturing = false }
            do {
                let url = try await QuickRailCapture.capture(screen: selection.screen, rect: selection.rect, excluding: excluded)
                self.status.screenRecordingAllowed = true
                if let target, self.locate(target)?.pane.isNativeAgent == true {
                    self.send(url, to: target, screen: selection.screen)
                } else {
                    self.pendingScreenshot = url
                    self.showList(mode: .pick, screen: selection.screen)
                }
            } catch {
                self.report(error)
            }
        }
    }

    /// Adds the screenshot to the agent's draft and opens its chat, ready
    /// for the person to say what to do with it.
    private func send(_ url: URL, to pane: PaneId, screen: NSScreen) {
        guard let context, let found = locate(pane) else { return }
        openChat(found.pane, group: found.card.group, screen: screen)
        if !context.attachFiles([url], toAgent: pane) { NSSound.beep() }
        chatLease?.focusContent()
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
