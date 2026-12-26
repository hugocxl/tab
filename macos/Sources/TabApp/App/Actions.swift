import AppKit
import TabCore

/// One function per shortcut: what each `ShortcutId` does in the main
/// window, from its key, the menu bar or the palette.
@MainActor
final class Actions {
    unowned let model: AppModel
    weak var window: MainWindowController?

    init(model: AppModel) {
        self.model = model
    }

    private var terminal: TerminalPane? {
        model.activePane.flatMap { model.panes.controller(for: $0) } as? TerminalPane
    }

    /// Commands that need a regular repository. A project shows only its
    /// coordinator and the thread it inspects, so from a project they run
    /// in its server's Home, as New Home Terminal does.
    static let homeCommands: Set<ShortcutId> = [
        .goToFile, .findInFiles, .newWorktree, .switchWorktree,
        .splitRight, .splitDown, .newTab, .newAgent, .existingTerminals,
        .newAgentPane, .newBrowserPane, .newSimulatorPane, .newAgentPaneBelow, .newBrowserPaneBelow, .newSimulatorPaneBelow,
    ]

    /// Runs `id`; false when it does nothing here, so the key goes on.
    @discardableResult
    func perform(_ id: ShortcutId) -> Bool {
        let current = model.currentRepository
        if current.isProject {
            // Close Tab closes the thread a project shows, never the project.
            if id == .closeTab {
                model.closePane()
                return true
            }
            // A project has no Files or Source Control; its own right sidebar opens in their
            // place, so their keys never leave the project.
            if id == .toggleFiles || id == .toggleSourceControl {
                model.toggleRightSidebar()
                return true
            }
            if Self.homeCommands.contains(id) {
                let home = model.state.repositories.first { $0.home && $0.serverId == current.serverId } ?? model.state.home
                model.selectRepository(home.id)
            }
        }
        if let pane = model.activePane,
           let browser = model.controller(for: pane) as? BrowserPaneContent,
           browser.controller.perform(id) { return true }
        if let pane = model.activePane,
           let simulator = model.controller(for: pane) as? SimulatorPaneController,
           simulator.perform(id) { return true }
        if let pane = model.activePane,
           let agent = model.controller(for: pane) as? AgentPaneController,
           agent.performConversationShortcut(id) { return true }
        switch id {
        case .newTab: model.newTerminal()
        case .newAgent: model.newAgent()
        case .newHomeTab: model.newHomeTerminal()
        case .newTabInRepository: window?.openPalette(.newInRepository(.terminal))
        case .newAgentInRepository: window?.openPalette(.newInRepository(.agent))
        case .existingTerminals: window?.openPalette(.terminals(model.currentRepository.id))
        case .detachTerminal: model.detachTerminal()
        case .closeTab: model.closeTab()
        case .closePane: model.closePane()
        case .splitRight: model.split(.right)
        case .splitDown: model.split(.down)
        case .focusPaneLeft: model.focus(.left)
        case .focusPaneRight: model.focus(.right)
        case .focusPaneUp: model.focus(.up)
        case .focusPaneDown: model.focus(.down)
        case .toggleZoomPane: model.toggleZoom()
        case .equalizeSplits: model.equalizeSplits()
        case .nextTab: model.cycleCard(forward: true)
        case .previousTab: model.cycleCard(forward: false)
        case .nextRepository: model.cycleRepository(forward: true)
        case .previousRepository: model.cycleRepository(forward: false)
        case .nextNeedsYou: model.focusNextNeedsYou()
        case .addRepository: window?.openPalette(.addRepository(.local))
        case .selectTab1, .selectTab2, .selectTab3, .selectTab4, .selectTab5, .selectTab6, .selectTab7, .selectTab8, .selectTab9:
            model.selectCard(ShortcutId.tabs.firstIndex(of: id) ?? 0)
        case .selectRepository1, .selectRepository2, .selectRepository3, .selectRepository4, .selectRepository5, .selectRepository6,
             .selectRepository7, .selectRepository8, .selectRepository9:
            model.selectRepository(at: ShortcutId.repositories.firstIndex(of: id) ?? 0)
        case .copy: return terminalCommand(.copy)
        case .paste: return terminalCommand(.paste)
        case .find: return terminalCommand(.find)
        case .findNext: return terminalCommand(.findNext)
        case .findPrevious: return terminalCommand(.findPrevious)
        case .scrollToBottom: return terminalCommand(.scrollToBottom)
        case .previousPrompt: return terminalCommand(.previousPrompt)
        case .nextPrompt: return terminalCommand(.nextPrompt)
        case .selectCommandOutput: return terminalCommand(.selectCommandOutput)
        case .increaseFontSize: return terminalCommand(.increaseFontSize(1))
        case .decreaseFontSize: return terminalCommand(.decreaseFontSize(1))
        case .newWorktree:
            guard let parent = model.newWorktreeTarget else { return false }
            window?.newWorktree(parent: parent)
        case .switchWorktree:
            let current = model.currentRepository
            window?.openPalette(.worktrees(current.parentId ?? current.id))
        case .toggleSidebar: model.toggleSidebar()
        case .toggleFiles: model.toggleRightPanel("files")
        case .toggleSourceControl: model.toggleRightPanel("sourceControl")
        case .goToFile: window?.openPalette(.files)
        case .findInFiles: window?.openPalette(.find)
        case .toggleFullScreen: window?.window?.toggleFullScreen(nil)
        case .toggleThemePicker: window?.openPalette(.themes)
        case .toggleCommandPalette: window?.openPalette(.root)
        case .navigateBack: model.navigate(forward: false)
        case .navigateForward: model.navigate(forward: true)
        case .quit: NSApp.terminate(nil)
        case .hideApp: NSApp.hide(nil)
        case .hideOthers: NSApp.hideOtherApplications(nil)
        case .showAll: NSApp.unhideAllApplications(nil)
        case .minimize: window?.window?.miniaturize(nil)
        case .zoom: window?.window?.zoom(nil)
        case .endAllSessionsAndQuit: window?.endAllSessionsAndQuit()
        case .openSettings: window?.showSettings()
        case .installCommandLineTool: CommandLineInstaller.installAndReport(on: window?.window)
        case .newAgentPane: newPane(.agent, edge: .right)
        case .newBrowserPane: newPane(.browser, edge: .right)
        case .newSimulatorPane: newPane(.simulator, edge: .right)
        case .reopenBrowserPane:
            guard model.canReopenBrowserPane else { return false }
            model.reopenBrowserPane()
        case .newAgentPaneBelow: newPane(.agent, edge: .down)
        case .newBrowserPaneBelow: newPane(.browser, edge: .down)
        case .newSimulatorPaneBelow: newPane(.simulator, edge: .down)
        default: return false
        }
        return true
    }

    private func newPane(_ kind: PaneKind, edge: Direction) {
        model.newPane(kind, in: model.currentRepository.id, tab: model.activeTab?.id, edge: edge)
    }

    private func terminalCommand(_ command: TerminalCommand) -> Bool {
        guard let terminal else { return false }
        terminal.perform(command)
        return true
    }

    func clearSidebarFilter() {
        window?.sidebar.clearFilter()
    }
}
