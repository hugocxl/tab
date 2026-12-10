import AppKit
import TabCore
import TabProtocol
import TabClient
import XCTest
@testable import TabApp

@MainActor
final class AddProviderTests: XCTestCase {
    func testAnotherAccountOfAKindGetsAFolderOfItsOwn() throws {
        let empty = AgentProviderSettings()
        let firstClaude = AddProviderSheet.Draft(kind: .claude, settings: empty)
        XCTAssertEqual(firstClaude.id, "claude")
        XCTAssertEqual(firstClaude.home, "", "the first Claude uses its default config folder")
        XCTAssertTrue(firstClaude.installIntegration, "Tab integration is enabled by default for supported kinds")

        let settings = AgentProviderSettings(providers: [.builtIn(.claude), .builtIn(.codex)])
        var first = AddProviderSheet.Draft(kind: .acp, settings: settings)
        XCTAssertEqual(first.id, "acp")
        XCTAssertFalse(first.installIntegration, "custom ACP agents have no built-in Tab integration")
        XCTAssertEqual(first.configError(), "Enter the agent's command.")
        first.executable = "qwen"
        first.arguments = "--acp"
        XCTAssertEqual(first.config.arguments, ["--acp"])

        var claude = AddProviderSheet.Draft(kind: .claude, settings: settings)
        XCTAssertEqual(claude.home, "~/.claude-2", "a second Claude signs in to its own folder")
        claude.setLabel("Work", settings: settings)
        XCTAssertEqual(claude.id, "claude-work")
        XCTAssertEqual(claude.home, "~/.claude-work", "the folder follows the label until edited")
        claude.accentColor = "#8E4BF2"
        claude.useAPIKey = true
        XCTAssertEqual(claude.configError(), "Enter the API key.")
        claude.apiKey = "sk-test"
        let config = claude.config
        XCTAssertEqual(config.name, "Work")
        XCTAssertEqual(config.home, "~/.claude-work")
        XCTAssertEqual(config.environment, [AgentProviderVariable(name: "ANTHROPIC_API_KEY", value: "sk-test")])
        XCTAssertEqual(config.accentColor, "#8E4BF2")
        XCTAssertNoThrow(try config.validate())

        var codex = AddProviderSheet.Draft(kind: .codex, settings: settings)
        codex.setLabel("Personal", settings: settings)
        XCTAssertEqual(codex.shadowHome, "~/.codex-tab/personal", "a second Codex shares the Codex folder but not its sign-in")
        XCTAssertEqual(codex.home, "")
        codex.id = "codex"
        codex.idEdited = true
        XCTAssertEqual(codex.identityError(settings), "Another provider has the ID “codex”.")
    }

    func testASecondAccountMustBeToldApartAndIsWarnedWhenItWouldShareASignIn() {
        let settings = AgentProviderSettings(providers: [.builtIn(.claude)])
        var work = AddProviderSheet.Draft(kind: .claude, settings: settings)
        XCTAssertEqual(work.accentColor, AgentProviderConfig.accentColors.first, "another account starts with a color of its own")
        XCTAssertEqual(work.identityError(settings), "Enter a label, such as Work or Personal, to tell it apart from “Claude Code”.")
        work.setLabel("claude code", settings: settings)
        XCTAssertEqual(work.identityError(settings), "Another Claude Code provider is called “claude code”.")
        work.setLabel("Work", settings: settings)
        XCTAssertNil(work.identityError(settings))
        XCTAssertNil(work.sharedSignIn(settings), "its own folder is its own sign-in")
        let state = AgentProvidersState(settings: settings, health: [
            AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn, email: "me@example.com", checkedAt: Date()),
        ])
        let sameEmail = AgentProviderHealth(provider: "claude", installed: true, version: "2.1.323", auth: .signedIn,
                                            email: "Me@Example.com", checkedAt: Date())
        XCTAssertEqual(AddProviderSheet.warning(work, health: sameEmail, state: state),
                       "Signed in as me@example.com, the same account as “Claude Code”.")

        work.home = "~/.claude"
        XCTAssertEqual(work.sharedSignIn(settings)?.id, "claude")
        XCTAssertEqual(AddProviderSheet.warning(work, health: nil, state: state),
                       "“Claude Code” already signs in from ~/.claude, so both would be one account. Choose another folder to add a different account.")

        // Antigravity keeps one Google sign-in per Mac, so another account starts on an API key.
        let agy = AgentProviderSettings(providers: [.builtIn(.antigravity)])
        var second = AddProviderSheet.Draft(kind: .antigravity, settings: agy)
        XCTAssertTrue(second.useAPIKey)
        second.useAPIKey = false
        XCTAssertEqual(second.sharedSignIn(agy)?.id, "antigravity")

        let gemini = AddProviderSheet.Draft(kind: .gemini, settings: AgentProviderSettings(providers: [.builtIn(.gemini)]))
        XCTAssertEqual(gemini.home, "~/.gemini-2", "another Gemini CLI account gets a home folder of its own")
        XCTAssertNil(gemini.sharedSignIn(AgentProviderSettings(providers: [.builtIn(.gemini)])))
    }

    func testTheFoundCLIFillsTheExecutableUntilOneIsTyped() {
        var draft = AddProviderSheet.Draft(kind: .claude, settings: AgentProviderSettings())
        draft.suggest(executable: "/Users/me/.local/bin/claude")
        XCTAssertEqual(draft.executable, "/Users/me/.local/bin/claude")
        draft.suggest(executable: "/opt/homebrew/bin/claude")
        XCTAssertEqual(draft.executable, "/opt/homebrew/bin/claude", "a better find replaces an untouched suggestion")
        draft.executable = "/usr/local/bin/claude-beta"
        draft.suggest(executable: "/opt/homebrew/bin/claude")
        XCTAssertEqual(draft.executable, "/usr/local/bin/claude-beta", "what the user typed stays")

        var codex = AddProviderSheet.Draft(kind: .codex, settings: AgentProviderSettings())
        codex.suggest(executable: "/Users/me/.nvm/versions/node/v24.1.0/bin/codex")
        XCTAssertEqual(codex.executable, "codex", "a path an upgrade leaves behind is filled in by name")
    }

    func testTheConfigStepSaysWhatItFoundOfTheCLI() {
        let draft = AddProviderSheet.Draft(kind: .claude, settings: AgentProviderSettings())
        XCTAssertEqual(AddProviderSheet.status(draft, health: nil, checking: true).text, "Checking Claude Code…")
        let signedIn = AgentProviderHealth(provider: "claude", installed: true, version: "2.1.323", auth: .signedIn,
                                           account: "Claude Team subscription", email: "me@example.com", checkedAt: Date())
        XCTAssertEqual(AddProviderSheet.status(draft, health: signedIn, checking: false).text,
                       "Claude Code 2.1.323 · Signed in as me@example.com · Claude Team subscription")
        let missing = AgentProviderHealth(provider: "claude", installed: false, checkedAt: Date(), installCommand: "brew install claude")
        let status = AddProviderSheet.status(draft, health: missing, checking: false)
        XCTAssertTrue(status.problem)
        XCTAssertTrue(status.text.hasPrefix("Claude Code isn't installed."))
    }

    func testTheModelMenuSaysWhyAProviderCantRun() {
        let codex = AgentProviderConfig.builtIn(.codex)
        let signedOut = AgentProviderHealth(provider: "codex", installed: true, version: "0.171.0", auth: .signedOut,
                                            message: "Run `codex login` in a terminal to sign in.", checkedAt: Date(),
                                            signInCommand: "codex login")
        let reason = AgentProviderUnavailability(codex, health: signedOut)
        XCTAssertEqual(reason?.badge, "Signed out")
        XCTAssertEqual(reason?.detail, "Codex: Unavailable. Run `codex login` in a terminal to sign in.")
        XCTAssertEqual(reason?.signInCommand, "codex login")

        let ready = AgentProviderHealth(provider: "codex", installed: true, version: "0.171.0", auth: .signedIn, checkedAt: Date())
        XCTAssertNil(AgentProviderUnavailability(codex, health: ready))
        XCTAssertNil(AgentProviderUnavailability(codex, health: nil), "an unchecked provider isn't blocked")
        let unknown = AgentProviderHealth(provider: "codex", installed: true, auth: .unknown, checkedAt: Date())
        XCTAssertNil(AgentProviderUnavailability(codex, health: unknown), "a sign-in Tab can't read may still work")
    }

    func testEmptyProvidersShowEmptyStateInAgentPaneAndAnyProviderCanBeDeleted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tab-providers-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = PreviewSettingsHost()
        let store = SettingsStore(dirs: TabDirs(root: root), configFile: root.appendingPathComponent("user-settings.json"), host: host,
                                  theme: AppTheme(catalog: ThemeCatalog(entries: []), systemIsDark: true))
        let page = SettingsModel(store: store)
        page.select(.agents)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.agentProviders?.settings.providers, [], "starts empty until providers are added")

        let added = store.addAgentProvider(AgentProviderConfig(id: "claude", kind: .claude, name: "Personal"))
        XCTAssertEqual(added, "claude")
        XCTAssertEqual(store.agentProviders?.settings.providers.map(\.id), ["claude"])
        store.removeAgentProvider("claude")
        XCTAssertEqual(store.agentProviders?.settings.providers, [], "any configured provider can be deleted")

        var openedSettings = false
        let pane = AgentPaneController(session: SessionId(), repository: RepositoryId(), provider: .claude) { _ in
            AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude, accessMode: .fullAccess)
        }
        defer { pane.dispose() }
        pane.loadProviders = { AgentProvidersState(settings: AgentProviderSettings()) }
        pane.loadModelCatalog = { _, _ in .init(models: []) }
        pane.openAgentSettings = { _ in openedSettings = true }
        pane.refresh()
        for _ in 0..<50 where pane.surface.providerGap == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(pane.surface.providerGap, .noneAdded)
        pane.surface.configureProviders.onPress?()
        XCTAssertTrue(openedSettings)
    }

    func testAnotherComputersProvidersAreEditedThereAndCopiedFromThisMac() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tab-providers-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = PreviewSettingsHost()
        let mini = ServerId()
        host.remoteComputers = [AgentComputer(id: mini, name: "mini", connected: true)]
        let work = AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work",
                                       home: NSHomeDirectory() + "/.claude-work", environment: [AgentProviderVariable(name: "A", value: "1")])
        host.providers = AgentProvidersState(settings: AgentProviderSettings(providers: [.builtIn(.codex), work]))
        host.remoteProviders[mini] = AgentProvidersState(settings: AgentProviderSettings(providers: [.builtIn(.codex)]))
        let store = SettingsStore(dirs: TabDirs(root: root), configFile: root.appendingPathComponent("user-settings.json"), host: host,
                                  theme: AppTheme(catalog: ThemeCatalog(entries: []), systemIsDark: true))
        let page = SettingsModel(store: store)
        page.select(.agents)
        try await Task.sleep(nanoseconds: 50_000_000)

        page.showAgents(on: mini)
        XCTAssertNil(store.agentProviders, "this Mac's providers aren't shown as the other computer's")
        for _ in 0..<50 where store.copyableAgentProviders.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.agentComputerName, "mini")
        XCTAssertEqual(store.agentProviders?.settings.providers.map(\.id), ["codex"])
        XCTAssertEqual(store.copyableAgentProviders.map(\.id), ["claude-work"], "only what the other computer lacks")
        XCTAssertTrue(page.lastBuild?.rowIds.contains("agent-computer") == true)

        store.copyAgentProviders(["claude-work"])
        for _ in 0..<50 where host.remoteProviders[mini]?.settings.providers.count != 2 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let copied = try XCTUnwrap(host.remoteProviders[mini]?.settings.provider("claude-work"))
        XCTAssertEqual(copied.home, "~/.claude-work", "a folder in this Mac's home names the same folder in the other's")
        XCTAssertEqual(copied.environment, work.environment)
        XCTAssertEqual(host.providers.settings.providers.count, 2, "this Mac's providers are left alone")
        XCTAssertTrue(store.copyableAgentProviders.isEmpty)

        store.removeAgentProvider("codex")
        for _ in 0..<50 where host.remoteProviders[mini]?.settings.provider("codex") != nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(host.remoteProviders[mini]?.settings.provider("codex"))
        XCTAssertNotNil(host.providers.settings.provider("codex"), "removing it there keeps this Mac's")

        page.showAgents(on: .local)
        for _ in 0..<50 where store.agentProviders == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.agentProviders?.settings.providers.map(\.id), ["codex", "claude-work"])
        XCTAssertTrue(store.copyableAgentProviders.isEmpty, "nothing to copy into this Mac itself")
    }

    /// Adding ends on a result, not a closed sheet: what the provider can do now, the action
    /// that fixes it, and the provider's page once the result is dismissed.
    func testAddingShowsTheResultAndOpensThePageOnDone() {
        let state = AgentProvidersState(settings: AgentProviderSettings(), kinds: [.claude])
        var saved: [AgentProviderConfig] = [], opened: [String] = [], signIns: [String] = []
        var status: AgentProviderStatusPresentation?
        let sheet = AddProviderSheet(state: state, probe: nil, detected: [.claude: "/opt/homebrew/bin/claude"]) { config, _ in
            saved.append(config)
            return true
        }
        sheet.status = { _ in status }
        sheet.signIn = { _, command in signIns.append(command) }
        sheet.finished = { opened.append($0.id) }
        sheet.next()
        sheet.next()
        sheet.next()
        XCTAssertEqual(saved.map(\.id), ["claude"])
        XCTAssertEqual(sheet.step, .done, "the sheet stays to say what happened")
        XCTAssertEqual(sheet.resultTitle, "Claude Code was added")

        status = AgentProviderStatusPresentation(level: .blocked, title: "Needs sign-in", detail: "Claude Code isn't signed in here.",
                                                 action: .signIn)
        sheet.resultChanged()
        XCTAssertEqual(sheet.resultTitle, "Claude Code was added, but it can't start yet")
        XCTAssertEqual(sheet.resultDetail, "Needs sign-in. Claude Code isn't signed in here.")
        XCTAssertEqual(sheet.resultSignInCommand, AgentChatProvider.claude.spec.signInCommand)

        status = AgentSignIn(replacing: nil).presentation(.builtIn(.claude))
        sheet.resultChanged()
        XCTAssertEqual(sheet.resultTitle, "Claude Code was added. Waiting for sign-in…")
        XCTAssertNil(sheet.resultSignInCommand, "the sign-in under way isn't offered again")

        status = AgentProviderStatusPresentation(level: .ready, title: "Ready", detail: "Signed in as me@example.com")
        sheet.resultChanged()
        XCTAssertEqual(sheet.resultTitle, "Claude Code is ready")
        sheet.next()
        XCTAssertEqual(opened, ["claude"], "Done opens the provider's page")
    }

    /// A provider that can't be saved keeps the form open with the reason.
    func testAProviderThatCannotBeSavedKeepsTheForm() {
        let state = AgentProvidersState(settings: AgentProviderSettings(), kinds: [.claude])
        let sheet = AddProviderSheet(state: state, probe: nil, detected: [:]) { _, _ in false }
        sheet.addError = { "Remove a provider before adding another." }
        sheet.next()
        sheet.next()
        sheet.next()
        XCTAssertEqual(sheet.step, .config)
        XCTAssertNil(sheet.added)
    }

    /// A custom agent's command is checked where it runs before it is added.
    func testACustomAgentsCommandIsCheckedBeforeItIsAdded() {
        var draft = AddProviderSheet.Draft(kind: .acp, settings: AgentProviderSettings())
        XCTAssertEqual(AddProviderSheet.status(draft, health: nil, checking: true).text, "", "nothing to check until a command is typed")
        draft.executable = "qwen"
        XCTAssertEqual(AddProviderSheet.status(draft, health: nil, checking: true).text, "Checking qwen…")
        let missing = AgentProviderHealth(provider: "acp", installed: false, checkedAt: Date())
        let status = AddProviderSheet.status(draft, health: missing, checking: false)
        XCTAssertTrue(status.problem)
        XCTAssertTrue(status.text.hasPrefix("qwen wasn't found."), status.text)
        let found = AgentProviderHealth(provider: "acp", installed: true, checkedAt: Date(), executablePath: "/opt/homebrew/bin/qwen")
        XCTAssertEqual(AddProviderSheet.status(draft, health: found, checking: false).text, "Found at /opt/homebrew/bin/qwen.")
    }

    /// A sign-in started from Settings is waited for until a check finds the provider signed
    /// in, with no timer: the server says when its providers change.
    func testASignInFromSettingsIsFollowedUntilTheProviderIsSignedIn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tab-providers-signin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = PreviewSettingsHost()
        let signedOut = AgentProviderHealth(provider: "claude", installed: true, version: "2.1.323", auth: .signedOut, checkedAt: Date(),
                                            signInCommand: "claude auth login")
        host.providers = AgentProvidersState(settings: AgentProviderSettings(providers: [.builtIn(.claude)]), health: [signedOut])
        let store = SettingsStore(dirs: TabDirs(root: root), configFile: root.appendingPathComponent("user-settings.json"), host: host,
                                  theme: AppTheme(catalog: ThemeCatalog(entries: []), systemIsDark: true))
        let page = SettingsModel(store: store)
        page.select(.agents)
        for _ in 0..<100 where store.agentProviders?.health("claude") == nil { try await Task.sleep(nanoseconds: 20_000_000) }

        store.signInAgentProvider("claude")
        XCTAssertEqual(host.terminalCommands, ["claude auth login"])
        XCTAssertEqual(page.providerStatus(.builtIn(.claude), health: signedOut, run: nil).title, "Waiting for sign-in…")

        let signedIn = AgentProviderHealth(provider: "claude", installed: true, version: "2.1.323", auth: .signedIn,
                                           email: "me@example.com", checkedAt: Date())
        host.providers.health = [signedIn]
        store.agentProvidersChanged(on: .local)
        for _ in 0..<100 where store.agentSignIns["claude"] != nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNil(store.agentSignIns["claude"], "the wait ends by itself")
        XCTAssertEqual(page.providerStatus(.builtIn(.claude), health: signedIn, run: nil).level, .ready)
    }

    func testCredentialVariablesAreMaskedUntilRevealed() {
        for name in ["ANTHROPIC_API_KEY", "GH_TOKEN", "client_secret", "DB_PASSWORD", "ANTHROPIC_AUTH_TOKEN"] {
            XCTAssertTrue(SettingsModel.isSecretVariable(name), name)
        }
        for name in ["ANTHROPIC_BASE_URL", "CLAUDE_CONFIG_DIR", "HTTPS_PROXY"] {
            XCTAssertFalse(SettingsModel.isSecretVariable(name), name)
        }
    }

    func testAProviderForAnotherComputerIsntSuggestedFromThisMac() {
        let state = AgentProvidersState(settings: AgentProviderSettings())
        let sheet = AddProviderSheet(state: state, probe: nil, computer: "mini") { _, _ in true }
        XCTAssertTrue(sheet.detected.isEmpty, "this Mac's CLIs say nothing of the other computer's")
        let missing = AgentProviderHealth(provider: "codex", installed: false, checkedAt: Date())
        XCTAssertEqual(AgentProviderUnavailability(.builtIn(.codex), health: missing, computer: "mini")?.reason,
                       "Codex wasn't found on mini")
        XCTAssertEqual(AgentProviderUnavailability(.builtIn(.codex), health: missing)?.setUpTitle, "Install in Settings…")
    }

    /// An install that finishes from Settings refreshes what depends on the CLI being there,
    /// such as AI usage, as a saved change does.
    func testAFinishedInstallIsReadWhenTheServerSaysItsProvidersChanged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tab-providers-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = PreviewSettingsHost()
        let running = AgentProviderMaintenance(provider: "codex", action: .install, command: "npm i -g @openai/codex",
                                               status: .running, startedAt: Date())
        host.providers = AgentProvidersState(settings: AgentProviderSettings(providers: [.builtIn(.codex)]), maintenance: [running])
        let store = SettingsStore(dirs: TabDirs(root: root), configFile: root.appendingPathComponent("user-settings.json"), host: host,
                                  theme: AppTheme(catalog: ThemeCatalog(entries: []), systemIsDark: true))
        let page = SettingsModel(store: store)
        page.select(.agents)
        try await Task.sleep(nanoseconds: 50_000_000)

        store.maintainAgentProvider("codex", action: .install)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.agentProviders?.maintenance.first?.isRunning, true)
        var finished = running
        finished.status = .succeeded
        finished.finishedAt = Date()
        host.providers.maintenance = [finished]
        // The server's `changed(topic: .agentProviders)` event, as the window forwards it.
        store.agentProvidersChanged(on: .local)
        for _ in 0..<150 where store.agentProviders?.maintenance.first?.isRunning != false {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.agentProviders?.maintenance.first?.status, .succeeded)
    }

    func testPortableCopyDropsMachineSpecificStandardCLIPathsAndKeepsCustomOnes() {
        let agy = AgentProviderConfig(id: "antigravity", kind: .antigravity, executable: "/opt/homebrew/bin/agy")
        XCTAssertNil(SettingsStore.portable(agy, home: "/Users/hugo").executable,
                     "a standard CLI path is cleared so the remote computer resolves it from its own PATH")

        let claudePersonal = AgentProviderConfig(id: "claude-personal", kind: .claude, name: "Personal",
                                                 executable: "/Users/hugo/.local/bin/claude",
                                                 home: "/Users/hugo/.claude-personal")
        let portableClaude = SettingsStore.portable(claudePersonal, home: "/Users/hugo")
        XCTAssertNil(portableClaude.executable)
        XCTAssertEqual(portableClaude.home, "~/.claude-personal")

        let customClaude = AgentProviderConfig(id: "claude-beta", kind: .claude, executable: "/Users/hugo/bin/claude-beta")
        XCTAssertEqual(SettingsStore.portable(customClaude, home: "/Users/hugo").executable, "~/bin/claude-beta",
                       "a custom binary name stays portable with ~")

        let acp = AgentProviderConfig(id: "acp-qwen", kind: .acp, executable: "/Users/hugo/.local/bin/qwen")
        XCTAssertEqual(SettingsStore.portable(acp, home: "/Users/hugo").executable, "~/.local/bin/qwen",
                       "custom ACP agents have no default executable to fall back to")
    }

    func testNewIDDoesNotDuplicateTheProviderKindPrefix() {
        let withEnterprise = AgentProviderSettings(providers: [
            AgentProviderConfig(id: "claude-enterprise", kind: .claude, name: "Enterprise"),
        ])
        XCTAssertEqual(withEnterprise.newID(.claude, label: "Claude Personal"), "claude-personal")
        XCTAssertEqual(withEnterprise.newID(.claude, label: "Claude Code Personal"), "claude-personal")
        XCTAssertEqual(withEnterprise.newID(.claude, label: "Claude"), "claude")

        var draft = AddProviderSheet.Draft(kind: .claude, settings: withEnterprise)
        draft.setLabel("Claude Personal", settings: withEnterprise)
        XCTAssertEqual(draft.id, "claude-personal")
        XCTAssertEqual(draft.home, "~/.claude-personal", "folder does not double the claude prefix")
    }

    func testCopyStillWritesWhenSwitchingComputersAndRechecksAfterInFlightCheck() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tab-providers-copy-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = PreviewSettingsHost()
        let mini = ServerId()
        host.remoteComputers = [AgentComputer(id: mini, name: "Mac Mini M2 Pro", connected: true)]
        host.providers = AgentProvidersState(settings: AgentProviderSettings(providers: [
            AgentProviderConfig(id: "codex", kind: .codex, executable: "/opt/homebrew/bin/codex"),
            AgentProviderConfig(id: "antigravity", kind: .antigravity, executable: "/opt/homebrew/bin/agy"),
        ]))
        host.remoteProviders[mini] = AgentProvidersState(settings: AgentProviderSettings())
        let store = SettingsStore(dirs: TabDirs(root: root), configFile: root.appendingPathComponent("user-settings.json"), host: host,
                                  theme: AppTheme(catalog: ThemeCatalog(entries: []), systemIsDark: true))
        let page = SettingsModel(store: store)
        page.select(.agents)
        try await Task.sleep(nanoseconds: 50_000_000)

        page.showAgents(on: mini)
        for _ in 0..<50 where store.copyableAgentProviders.count != 2 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        store.copyAgentProviders(["codex", "antigravity"])
        // Immediately switch back to This Mac before the async write completes.
        page.showAgents(on: .local)
        for _ in 0..<50 where host.remoteProviders[mini]?.settings.providers.count != 2 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let remoteProviders = try XCTUnwrap(host.remoteProviders[mini]?.settings.providers)
        XCTAssertEqual(remoteProviders.map(\.id), ["codex", "antigravity"])
        XCTAssertEqual(remoteProviders.map(\.executable), [nil, nil], "copied providers resolve CLIs on the remote PATH")
    }
}
