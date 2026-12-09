import AppKit
import TabClient
import TabCore

/// Starts the app: the model, the main window, the menu bar, `app.sock`,
/// and folders opened from Finder or `tab <folder>`.
@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private let dirs: TabDirs
    private var model: AppModel?
    private var windowController: MainWindowController?
    private var socket: AppSocketHandler?
    private var pendingFolders: [String] = []
    /// Prompt links that opened Tab before its model was ready.
    private var pendingLinks: [URL] = []
    private var terminating = false

    public init(dirs: TabDirs, folder: String?) {
        self.dirs = dirs
        if let folder { pendingFolders.append(folder) }
        super.init()
    }

    public func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
        )
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let theme = AppTheme.shared
        theme.followSystem()
        let model = AppModel(dirs: dirs, theme: theme)
        self.model = model
        // Before anything reads the updater, which announces the update once the person is back.
        let quietRelaunch = QuietRelaunchMarker.take(dirs.root.appendingPathComponent("quiet-relaunch"))
        model.launchedQuietly = quietRelaunch != nil
        // The model has applied the saved theme names: read those themes now,
        // before the window exists, and the rest in the background.
        theme.loadSelectedThemes(customDirectory: dirs.themes)
        Task { await theme.loadCatalog(customDirectory: dirs.themes) }
        Task.detached(priority: .utility) {
            do {
                try AgentIntegrations.current().refresh()
            } catch {
                Log.app.error("agent integrations: \(String(describing: error), privacy: .public)")
            }
        }
        let controller = MainWindowController(model: model)
        windowController = controller
        NSApp.mainMenu = MenuBarBuilder.build(keymap: model.settings.keymap, actions: controller.actions, available: Self.features)
        let socket = AppSocketHandler(model: model)
        do {
            try socket.listen()
        } catch {
            Log.app.error("app.sock: \(error.localizedDescription, privacy: .public)")
            FileHandle.standardError.write(Data("Tab: app.sock: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
        self.socket = socket
        model.start()
        if let quietRelaunch, quietRelaunch != .active, pendingFolders.isEmpty {
            // Back as it was before the update, without taking focus.
            controller.window?.orderBack(nil)
            if quietRelaunch == .hidden { NSApp.hide(nil) }
        } else {
            controller.show()
            for folder in pendingFolders { model.addRepository(folder) }
            pendingFolders = []
            NSApp.activate(ignoringOtherApps: true)
        }
        for link in pendingLinks { model.openPromptLink(link) }
        pendingLinks = []
    }

    /// What this build can offer in its menus.
    static var features: Set<ShortcutFeature> {
        var features: Set<ShortcutFeature> = [.notifications, .appHiding, .updates]
        if Executable.currentURL().flatMap(Executable.containingBundle(of:)) != nil { features.insert(.commandLineTool) }
        return features
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.scheme == "tab" {
                handle(url)
                continue
            }
            var isDirectory: ObjCBool = false
            guard url.isFileURL, FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue
            else { continue }
            if let model { model.addRepository(url.path) } else { pendingFolders.append(url.path) }
        }
        windowController?.bringToFront()
    }

    @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: text) else { return }
        handle(url)
    }

    /// `tab://pair` opens the pairing code in Settings → Mobile; `tab://new?prompt=…`
    /// opens a new agent pane with the prompt as an unsent draft.
    private func handle(_ url: URL) {
        guard url.scheme == "tab" else { return }
        if url.host == "new" {
            guard let model else { return pendingLinks.append(url) }
            if !model.openPromptLink(url) { model.presenter?.showToast("That link has no prompt to open.", style: .error) }
            return
        }
        if url.host == "pair" || url.path.hasPrefix("/pair") {
            windowController?.showSettings(.mobile)
        }
        windowController?.bringToFront()
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        windowController?.bringToFront()
        return true
    }

    private var terminationPending = false

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, let controller = windowController, !terminating else { return .terminateNow }
        guard !model.updater.isInstalling else { return .terminateCancel }
        guard !terminationPending else { return .terminateCancel }
        // AppKit's terminate-later loop does not run main-actor tasks. Keep
        // the normal event loop alive until drafts are saved, then quit again.
        terminationPending = true
        let editors = model.openEditors.filter(\.isDirty)
        guard !editors.isEmpty else {
            finishAfterSavingDrafts()
            return .terminateCancel
        }
        EditorPaneController.confirmClose(editors, window: controller.window) { [weak self] proceed in
            guard proceed else {
                self?.terminationPending = false
                self?.model?.updater.terminationCancelled()
                return
            }
            self?.finishAfterSavingDrafts()
        }
        return .terminateCancel
    }

    private func finishAfterSavingDrafts() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.model?.flushAgentDrafts()
                // Restart may have been clicked while this save was suspended.
                guard self.model?.updater.isInstalling != true else {
                    self.terminationPending = false
                    return
                }
                if let updater = self.model?.updater { await Self.installOnQuit(updater) }
                self.finish()
                NSApp.terminate(nil)
            } catch {
                self.terminationPending = false
                self.model?.updater.terminationCancelled()
                let alert = NSAlert()
                alert.messageText = "Your agent drafts could not be saved"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "Keep Tab open")
                alert.runModal()
            }
        }
    }

    /// Installs a ready update as Tab quits, so the next launch opens it.
    /// Gives up waiting after a while, but never quits halfway through
    /// replacing the app.
    private static func installOnQuit(_ updater: UpdaterController) async {
        final class Done { var value = false }
        let done = Done()
        let work = Task { @MainActor in
            await updater.prepareForQuit()
            done.value = true
        }
        let deadline = Date().addingTimeInterval(UpdaterController.quitInstallTimeout)
        while !done.value, Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        guard !done.value else { return }
        work.cancel()
        while updater.isInstalling { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// Quitting never ends terminals: the state is saved and the servers
    /// keep them.
    private func finish() {
        terminating = true
        model?.saveNow()
        model?.sidebarMemory.saveNow()
        model?.browserProfiles.saveHistories()
        // Quitting is certain now: an installed update may start the new app once this one is gone.
        model?.updater.relaunchOnTermination()
        model?.updater.stop()
        socket?.close()
    }
}
