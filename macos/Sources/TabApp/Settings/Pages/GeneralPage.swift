import AppKit
import TabCore

extension SettingsModel {
    func buildGeneral(_ b: SettingsPageBuilder) {
        let settings = store.settings
        b.row("close-behavior", b.segmented("close-behavior", ["Close sessions", "Detach"], selected: settings.window.closeBehavior == .detach ? 1 : 0) { [store] index in
            store.setCloseBehavior(index == 1 ? .detach : .closeSession)
        })
        b.row("confirm-process", b.toggle("confirm-process", settings.window.confirmRunningProcess) { [store] in
            store.setConfirmRunningProcess($0)
        })
        b.row("file-opener", fileOpenerPopUp(b))
        b.row("worktree-location", b.field("worktree-location", store.worktreeLocation, placeholder: TabConfig.defaultWorktreeLocation) { [store] in
            store.setWorktreeLocation($0)
        })
        let summary = store.updaterSummary
        let actionControl: SettingControl
        let primary = SettingControl.button(ButtonSpec(
            title: summary.buttonTitle,
            style: summary.action == .install ? .primary : .normal,
            enabled: summary.buttonEnabled
        ) { [store] in
            store.performUpdaterAction(summary.action)
        })
        if summary.canRelaunchWhenIdle && !summary.relaunchWhenIdle {
            let idle = SettingControl.button(ButtonSpec(title: "Relaunch when Idle") { [store] in
                store.scheduleRelaunchWhenIdle()
            })
            actionControl = .row([idle, primary])
        } else {
            actionControl = primary
        }
        b.row("update-status", actionControl, description: summary.detail)
        b.row("update-auto-download", b.toggle("update-auto-download", settings.updates.automaticDownloads) { [store] in
            store.setAutomaticDownloads($0)
        })
        b.row("update-auto-install", b.toggle("update-auto-install", settings.updates.automaticInstall, enabled: settings.updates.automaticDownloads) { [store] in
            store.setAutomaticInstall($0)
        })
        b.row("update-auto-server-restart", b.toggle("update-auto-server-restart", settings.updates.automaticServerRestart) { [store] in
            store.setAutomaticServerRestart($0)
        })
    }

    static let choosingApplication = "choose.application"

    /// Where files clicked in a terminal open: Tab's editor, the default
    /// application, Finder, or a chosen app.
    private func fileOpenerPopUp(_ b: SettingsPageBuilder) -> SettingControl {
        let current = store.settings.openers.file
        var items = [
            Choice(id: OpenerSettings.tabEditor, title: "Tab editor"),
            Choice(id: "system.application", title: "Default application"),
            Choice(id: "system.finder", title: "Finder"),
        ]
        if !items.contains(where: { $0.id == current }) {
            items.append(Choice(id: current, title: Self.applicationName(current), separatorBefore: true))
        }
        items.append(Choice(id: Self.choosingApplication, title: "Other Application…", separatorBefore: true))
        return b.popUp("file-opener", items, selected: current) { [weak self] id in
            guard let self else { return }
            guard id == Self.choosingApplication else { return store.setFileOpener(id) }
            chooseApplication()
        }
    }

    static func applicationName(_ bundleId: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return bundleId }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Choose"
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url, let bundle = Bundle(url: url)?.bundleIdentifier else {
                return reload()
            }
            store.setFileOpener(bundle)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    func buildAppearance(_ b: SettingsPageBuilder) {
        let appearance = store.settings.appearance
        let entries = store.theme.catalog.entries
        for dark in [false, true] {
            let id = dark ? "dark-theme" : "light-theme"
            let current = dark ? appearance.darkTheme : appearance.lightTheme
            var items = entries.map { Choice(id: $0.name, title: $0.name) }
            if !items.contains(where: { $0.id == current }) {
                items.insert(Choice(id: current, title: current), at: 0)
            }
            b.row(id, b.popUp(id, items, selected: current) { [store] in store.setTheme(dark: dark, $0) })
        }
        for problem in store.theme.catalog.errors { b.note("dark-theme", problem, error: true) }
    }

    func buildInterface(_ b: SettingsPageBuilder) {
        let appearance = store.settings.appearance
        b.row("color-scheme", b.segmented("color-scheme", ["Auto", "Light", "Dark"], selected: InterfaceColorScheme.allCases.firstIndex(of: appearance.colorScheme) ?? 0) { [store] index in
            store.updateAppearance("color-scheme") { $0.colorScheme = InterfaceColorScheme.allCases[index] }
        })
        b.row("interface-style", b.segmented("interface-style", ["Classic", "Glass"], selected: appearance.interfaceStyle == .glass ? 1 : 0) { [store] index in
            store.updateAppearance("interface-style") { $0.interfaceStyle = index == 1 ? .glass : .classic }
        })
        do {
            b.row("glass-panes", b.toggle("glass-panes", appearance.glassPanes, enabled: appearance.interfaceStyle == .glass) { [store] value in
                store.updateAppearance("glass-panes") { $0.glassPanes = value }
            })
        }
        b.row("pane-style", b.segmented("pane-style", ["Comfortable", "Compact"], icons: [.paneComfortable, .paneCompact],
                                        selected: PaneStyle.allCases.firstIndex(of: appearance.paneStyle) ?? 0) { [store] index in
            store.updateAppearance("pane-style") { $0.paneStyle = PaneStyle.allCases[index] }
        })
        b.row("sidebar", b.toggle("sidebar", appearance.sidebarExpanded) { [store] value in
            store.updateAppearance("sidebar") { $0.sidebarExpanded = value }
        })
        b.row("sidebar-layout", b.segmented("sidebar-layout", ["Repositories", "Open Tabs"], selected: appearance.sidebarLayout == .tabs ? 1 : 0) { [store] index in
            store.updateAppearance("sidebar-layout") { $0.sidebarLayout = index == 1 ? .tabs : .repositories }
        })
        b.row("preserve-pane-width", b.toggle("preserve-pane-width", appearance.preservePaneWidth) { [store] value in
            store.updateAppearance("preserve-pane-width") { $0.preservePaneWidth = value }
        })
        b.row("sidebar-gesture", b.popUp("sidebar-gesture", [Choice(id: "off", title: "Off"), Choice(id: "swipe", title: "Swipe")], selected: appearance.sidebarGesture.rawValue) { [store] value in
            store.updateAppearance("sidebar-gesture") { $0.sidebarGesture = SidebarGesture(rawValue: value) ?? .off }
        })
        b.row("animation-style", b.segmented("animation-style", ["Snappy", "Natural", "Off"], selected: InterfaceAnimation.allCases.firstIndex(of: appearance.animationStyle) ?? 1) { [store] index in
            store.updateAppearance("animation-style") { $0.animationStyle = InterfaceAnimation.allCases[index] }
        })
    }
}
