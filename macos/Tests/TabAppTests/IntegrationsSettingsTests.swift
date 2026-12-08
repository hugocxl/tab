import AppKit
import TabClient
import TabCore
import TabProtocol
import XCTest
@testable import TabApp

@MainActor
final class IntegrationsSettingsTests: XCTestCase {
    private var root: URL!
    private var dirs: TabDirs!
    private var host: PreviewSettingsHost!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("tab-integrations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        dirs = TabDirs(root: root)
        host = PreviewSettingsHost()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func toggle(_ page: SettingsModel) throws -> ToggleSpec {
        let row = try XCTUnwrap(page.lastBuild?.rows.first { $0.id == "agent-provider-integration" })
        guard case .toggle(let spec)? = row.control else { throw XCTSkip("not a toggle") }
        return spec
    }

    /// Antigravity's sign-in method shows only the chosen method's key, saved as the variable
    /// that chooses it and kept out of the Variables list.
    func testAntigravitySignInMethodShowsOnlyItsOwnKey() async throws {
        let agy = AgentProviderConfig.builtIn(.antigravity)
        host.providers = AgentProvidersState(settings: AgentProviderSettings(providers: [agy]))
        let store = SettingsStore(dirs: dirs, configFile: dirs.root.appendingPathComponent("user-settings.json"), host: host, theme: AppTheme(catalog: ThemeCatalog(entries: []), systemIsDark: true))
        let page = SettingsModel(store: store)
        page.select(.agents)
        page.openProvider(agy.id)
        try await Task.sleep(nanoseconds: 50_000_000)
        page.reload()
        let method = try XCTUnwrap(page.lastBuild?.rows.first { $0.id == "agent-provider-sign-in-method" })
        guard case .choice(let choice)? = method.control else { return XCTFail("a pop-up") }
        XCTAssertEqual(choice.items.map(\.title), ["Google account", "Gemini API key", "Agent Platform API key"])
        XCTAssertEqual(choice.selected, "account")
        XCTAssertNil(page.lastBuild?.rows.first { $0.id == "agent-provider-sign-in-key" })

        choice.change("GOOGLE_API_KEY")
        try await Task.sleep(nanoseconds: 100_000_000)
        page.reload()
        XCTAssertEqual(host.providers.settings.providers.first?.environment, [AgentProviderVariable(name: "GOOGLE_API_KEY", value: "")])
        let key = try XCTUnwrap(page.lastBuild?.rows.first { $0.id == "agent-provider-sign-in-key" })
        guard case .text(let field)? = key.control else { return XCTFail("a field") }
        XCTAssertTrue(field.secret)
        XCTAssertNil(page.lastBuild?.rows.first { $0.id == "agent-provider-variables/0" }, "the key shows once, under Sign-in")
    }

    func testPerProviderIntegrationInstallsAndRemovesOnProviderPage() async throws {
        let claude = AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work", home: "~/.claude-work")
        host.providers = AgentProvidersState(settings: AgentProviderSettings(providers: [claude]))
        let store = SettingsStore(dirs: dirs, configFile: dirs.root.appendingPathComponent("user-settings.json"), host: host, theme: AppTheme(catalog: ThemeCatalog(entries: []), systemIsDark: true))
        let page = SettingsModel(store: store)
        page.select(.agents)
        try await Task.sleep(nanoseconds: 50_000_000)
        page.reload()
        XCTAssertNil(page.lastBuild?.rows.first { $0.id == "agent-integration" }, "global terminal integration is removed")

        page.openProvider(claude.id)
        try await Task.sleep(nanoseconds: 50_000_000)
        page.reload()
        XCTAssertFalse(try toggle(page).isOn)

        try toggle(page).change(true)
        try await Task.sleep(nanoseconds: 50_000_000)
        page.reload()

        XCTAssertTrue(try toggle(page).isOn)
        XCTAssertEqual(host.providerIntegrations[claude.id]?.hook, .installed)
        XCTAssertEqual(host.providerIntegrations[claude.id]?.skill, .installed)

        try toggle(page).change(false)
        try await Task.sleep(nanoseconds: 50_000_000)
        page.reload()

        XCTAssertFalse(try toggle(page).isOn)
        XCTAssertEqual(host.providerIntegrations[claude.id]?.isIntegrated, false)
    }
}
