import AppKit
import TabCore
import TabProtocol
import XCTest
@testable import TabApp
@testable import TabUsagePlugin

@MainActor
final class UsagePluginTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_000_000)

    private func window(_ id: String, used: Double, minutes: Int?, resetsIn: TimeInterval?) -> AgentUsageWindow {
        AgentUsageWindow(id: id, kind: .weekly, label: id, usedPercent: used, windowDurationMinutes: minutes,
                         resetsAt: resetsIn.map { now.addingTimeInterval($0) })
    }

    func testPaceComparesSpendingWithTimeGone() {
        let week = 7 * 24 * 60
        // Two days into a week: about 29% of the time is gone.
        let fiveDaysLeft: TimeInterval = 5 * 86_400
        XCTAssertEqual(UsageMath.pace(window("a", used: 53, minutes: week, resetsIn: fiveDaysLeft), now: now), .ahead)
        XCTAssertEqual(UsageMath.pace(window("b", used: 30, minutes: week, resetsIn: fiveDaysLeft), now: now), .on)
        XCTAssertEqual(UsageMath.pace(window("c", used: 5, minutes: week, resetsIn: fiveDaysLeft), now: now), .under)
        XCTAssertEqual(UsageMath.paceRemainingPercent(window("d", used: 0, minutes: week, resetsIn: fiveDaysLeft), now: now), 71)
        XCTAssertNil(UsageMath.pace(window("e", used: 10, minutes: nil, resetsIn: fiveDaysLeft), now: now))
        XCTAssertNil(UsageMath.pace(window("f", used: 10, minutes: week, resetsIn: nil), now: now))
    }

    func testCountdownsMatchT3Code() {
        XCTAssertEqual(UsageMath.duration(4 * 86_400 + 22 * 3600 + 59), "4d 22h")
        XCTAssertEqual(UsageMath.duration(4 * 3600 + 53 * 60), "4h 53m")
        XCTAssertEqual(UsageMath.duration(59), "0m")
        XCTAssertEqual(UsageMath.resetsIn(window("a", used: 0, minutes: 300, resetsIn: -5), now: now), "now")
        XCTAssertEqual(UsageMath.remainingPercent(window("b", used: 0.6, minutes: nil, resetsIn: nil)), 99)
    }

    func testActivatingAddsTheUsagePanel() throws {
        let dirs = try ModelFixtures.profile()
        addTeardownBlock { try? FileManager.default.removeItem(at: dirs.root) }
        let model = AppModel(dirs: dirs, theme: AppTheme(systemIsDark: true)) { _, _ in nil }
        model.plugins.activate(plugin: UsagePlugin())
        XCTAssertEqual(model.rightSidebarPanels.map(\.id), ["usage"])
        XCTAssertEqual(model.sidebarFooterItems.map(\.id), ["usage-summary"])
        model.selectRightPanel("usage")
        XCTAssertEqual(model.rightPanel, "usage")
        XCTAssertNotNil(model.rightPanelContent("usage"))
        model.plugins.deactivate(.usage)
        XCTAssertTrue(model.rightSidebarPanels.isEmpty)
        XCTAssertTrue(model.sidebarFooterItems.isEmpty)
        XCTAssertEqual(PluginCatalog.descriptor(for: .usage)?.panelIds, ["usage"])
    }

    func testSidebarFooterButtonTogglesFloatingCardAndCleansUpOnDeactivate() async throws {
        let dirs = try ModelFixtures.profile()
        addTeardownBlock { try? FileManager.default.removeItem(at: dirs.root) }
        let model = AppModel(dirs: dirs, theme: AppTheme(systemIsDark: true)) { _, _ in nil }
        let sidebar = SidebarViewController(model: model)
        sidebar.view.frame = NSRect(x: 0, y: 0, width: 270, height: 600)
        sidebar.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(sidebar.pluginFooterButtonIds.isEmpty)
        XCTAssertFalse(sidebar.isFooterCardOpen)

        model.plugins.activate(plugin: UsagePlugin())
        try await settle { sidebar.pluginFooterButtonIds == ["usage-summary"] }

        let fullList = sidebar.listFrame
        sidebar.toggleFooterCard("usage-summary")
        XCTAssertTrue(sidebar.isFooterCardOpen)
        // The list ends a gutter above the card, so its last card can scroll into view.
        sidebar.view.layoutSubtreeIfNeeded()
        let card = try XCTUnwrap(sidebar.footerCardFrame)
        XCTAssertEqual(sidebar.listFrame.maxY, card.minY - Metrics.gutter)
        XCTAssertEqual(card.minX, Metrics.gutter)
        XCTAssertEqual(card.maxX, sidebar.view.bounds.width)

        sidebar.toggleFooterCard("usage-summary")
        XCTAssertFalse(sidebar.isFooterCardOpen)
        sidebar.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(sidebar.listFrame, fullList)

        sidebar.toggleFooterCard("usage-summary")
        XCTAssertTrue(sidebar.isFooterCardOpen)

        model.plugins.deactivate(.usage)
        try await settle { sidebar.pluginFooterButtonIds.isEmpty && !sidebar.isFooterCardOpen }
        // Still wanted: it comes back with the plugin, and with a new sidebar as after a relaunch.
        XCTAssertEqual(model.appearance.sidebarCard, "usage-summary")
        model.plugins.activate(plugin: UsagePlugin())
        try await settle { sidebar.isFooterCardOpen }
        let relaunched = SidebarViewController(model: model)
        relaunched.view.frame = NSRect(x: 0, y: 0, width: 270, height: 600)
        relaunched.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(relaunched.isFooterCardOpen)
    }

    func testCompactCardShowsCompressedUsageAndSharesStoreWithPanel() async throws {
        let theme = AppTheme(systemIsDark: true)
        let identity = ServerId()
        let home = RepositoryDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        let server = ModelFakeServer(identity: identity, catalog: CatalogPage(server: identity, home: home.id, revision: 1, repositories: [home]))
        server.usageLimits = Self.sample(now: Date())
        let store = UsageStore()

        let card = UsageCompactCardController(theme: theme, store: store) { _ in (server, nil) }
        card.show(repository: (RepositoryId(), identity))
        try await settle { !card.rows.isEmpty }
        // Accounts keep the server's order and limits their kind's, whatever is used:
        // the side account reports Weekly first and is closest to a limit, yet stays second, Session first.
        XCTAssertEqual(card.rows.map { $0.limits.providerId }, ["claude", "claude-side", "codex", "grok"])
        XCTAssertEqual(card.rows[1].columns.map(\.label), ["Session", "Weekly"])
        XCTAssertEqual(card.rows[1].tone, .fine)
        XCTAssertEqual(card.rows[1].bar?.fraction, 0.4)
        XCTAssertEqual(card.rows[1].columnBars.map(\.marker), [0.6, 0.5])
        XCTAssertEqual(card.rows[2].bar?.marker, 0.69)
        XCTAssertNil(card.rows.last?.bar)
        // Accounts with a session limit show it beside their other limit.
        XCTAssertEqual(card.rows.map { $0.columns.map(\.kind) }, [[.session, .weekly], [.session, .weekly], [], []])
        XCTAssertGreaterThan(card.preferredHeight(forWidth: 250), 120)

        card.apply(UsageConfig(figure: .left))
        XCTAssertEqual(card.rows.map { $0.limits.providerId }, ["claude", "claude-side", "codex", "grok"])
        XCTAssertEqual(card.rows[1].bar?.fraction, 0.6)
        XCTAssertEqual(card.rows[1].columnBars.map(\.marker), [0.4, 0.5])
        XCTAssertEqual(card.rows[2].bar?.marker, 0.31)

        // Opening the right-sidebar panel with the same store sees the cached reading immediately.
        let panel = UsagePanelController(theme: theme, store: store) { _ in (server, nil) }
        panel.show(repository: (RepositoryId(), identity))
        XCTAssertEqual(panel.cards.count, 4)
    }

    func testPanelShowsOneCardPerAccountInAFixedOrder() async throws {
        let (controller, server) = makePanel(Self.sample(now: Date()))
        try await settle { !controller.cards.isEmpty }
        XCTAssertEqual(controller.cards.map { $0.limits.providerId }, ["claude", "claude-side", "codex", "grok"])
        let side = controller.cards[1]
        XCTAssertEqual(side.rows.map(\.usage.label), ["Session", "Weekly"])
        XCTAssertEqual(side.rows.last?.tone, .low)
        XCTAssertEqual(side.rows.last?.bar.fraction, 0.86)
        XCTAssertEqual(controller.filterMenu().items.map(\.title).prefix(4), ["All Providers  4", "Claude  2", "Codex  1", "Grok  1"])
        XCTAssertEqual(controller.cards.last?.limits.failure, "Grok is not signed in. Run `grok login` and try again.")

        // A reading where another account nears its limit moves nothing.
        var next = Self.sample(now: Date())
        next.providers[2].windows[0].usedPercent = 99
        next.providers[1].windows.append(.init(id: "monthly_spend", kind: .monthly, label: "Monthly spend", usedPercent: 100))
        next.providers[1].windows.insert(.init(id: "seven_day_opus", kind: .weekly, label: "Weekly · Opus", usedPercent: 99), at: 0)
        server.usageLimits = next
        controller.refresh(force: true)
        try await settle { controller.cards.count == 4 && controller.cards[1].rows.count == 4 }
        XCTAssertEqual(controller.cards.map { $0.limits.providerId }, ["claude", "claude-side", "codex", "grok"])
        XCTAssertEqual(controller.cards[1].rows.map(\.usage.label), ["Session", "Weekly · Opus", "Weekly", "Monthly spend"])
    }

    func testFilterMenuTextAndDetailsChangeTheCards() async throws {
        let (controller, _) = makePanel(Self.sample(now: Date()))
        try await settle { !controller.cards.isEmpty }
        controller.setFilter(.claude)
        XCTAssertEqual(controller.cards.map { $0.limits.providerId }, ["claude", "claude-side"])
        controller.setFigure(.left)
        XCTAssertEqual(controller.cards.last?.rows.first?.bar.fraction, 0.6)
        XCTAssertEqual(controller.cards.last?.rows.map(\.usage.label), ["Session", "Weekly"])
        controller.setFilter(nil)
        XCTAssertEqual(controller.cards.count, 4)
        // The text matches names, plans and accounts.
        controller.setQuery("side")
        XCTAssertEqual(controller.cards.map { $0.limits.providerId }, ["claude-side"])
        controller.setQuery("plus")
        XCTAssertEqual(controller.cards.map { $0.limits.providerId }, ["codex"])
        controller.setQuery("nobody")
        XCTAssertTrue(controller.cards.isEmpty)
        XCTAssertEqual(controller.messageText, "No accounts match the filter.")
        controller.setQuery("")
        XCTAssertEqual(controller.cards.count, 4)
    }

    /// Providers added or copied to a computer in Settings show in its usage at once,
    /// not after the next scheduled reading; a computer without any says where to add them.
    func testChangingAComputersProvidersReadsItsUsageAgain() async throws {
        let theme = AppTheme(systemIsDark: true)
        let identity = ServerId()
        let home = RepositoryDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        let server = ModelFakeServer(identity: identity, catalog: CatalogPage(server: identity, home: home.id, revision: 1, repositories: [home]))
        server.usageLimits = AgentUsageLimitsReply(providers: [])
        let panel = UsagePanelController(theme: theme, store: UsageStore()) { _ in (server, "mini") }
        panel.show(repository: (RepositoryId(), identity))
        try await settle { panel.messageText == "No providers" }
        XCTAssertEqual(UsagePanelController.noProvidersDetail(on: "mini"),
                       "Add providers for mini, or copy this Mac's, in Settings › Agents to see its plan limits.")

        server.usageLimits = Self.sample(now: Date())
        panel.providersChanged(ServerId())
        panel.tick()
        XCTAssertTrue(panel.cards.isEmpty, "another computer's change leaves this one's reading")
        panel.providersChanged(identity)
        try await settle { panel.cards.count == 4 }
    }

    func testSwitchingRepositoriesOnTheSameServerKeepsTheCards() async throws {
        let (controller, server) = makePanel(Self.sample(now: Date()))
        try await settle { !controller.cards.isEmpty }
        let before = controller.cards.map(ObjectIdentifier.init)
        controller.show(repository: (RepositoryId(), server.server.server))
        controller.tick()
        XCTAssertEqual(controller.cards.map(ObjectIdentifier.init), before)
        controller.setQuery("nobody")
        controller.setQuery("nobody")
        XCTAssertEqual(controller.messageText, "No accounts match the filter.")
    }

    func testSettingsChooseTheScheduleAndDefaults() throws {
        let decoded = try JSONDecoder().decode(UsageConfig.self, from: Data(#"{"refreshMinutes":-3,"order":"sideways","lowThreshold":99}"#.utf8))
        XCTAssertEqual(decoded, UsageConfig(refreshMinutes: 0, figure: .used, lowThreshold: 90))
        XCTAssertEqual(UsageConfig.refreshTitle(5), "Every 5 minutes")
        let controller = UsagePanelController(theme: AppTheme(systemIsDark: true)) { _ in nil }
        controller.apply(UsageConfig(refreshMinutes: 15, figure: .left))
        XCTAssertEqual(controller.figure, .left)
    }

    func testWordingFollowsHeadroom() {
        XCTAssertEqual(UsageMath.spelledDuration(3 * 86_400 + 12 * 3600 + 59), "3 days 12 h")
        XCTAssertEqual(UsageMath.spelledDuration(4 * 3600 + 12 * 60), "4 h 12 min")
        XCTAssertEqual(UsageMath.ago(now.addingTimeInterval(-7 * 60 - 5), now: now), "7 min ago")
        XCTAssertEqual(UsageMath.tone(window("a", used: 86, minutes: nil, resetsIn: nil), lowThreshold: 30), .low)
        XCTAssertEqual(UsageMath.tone(window("b", used: 95, minutes: nil, resetsIn: nil), lowThreshold: 30), .almostOut)
        XCTAssertEqual(UsageMath.tone(window("c", used: 100, minutes: nil, resetsIn: nil), lowThreshold: 30), .over)
        XCTAssertEqual(UsageMath.tone(window("d", used: 63, minutes: nil, resetsIn: nil), lowThreshold: 30), .fine)
    }

    /// Renders the panel to a PNG for visual review. Runs only with `TAB_SNAPSHOT_DIR` set.
    func testRenderUsagePanel() async throws {
        guard let output = ProcessInfo.processInfo.environment["TAB_SNAPSHOT_DIR"] else {
            throw XCTSkip("set TAB_SNAPSHOT_DIR to render snapshots")
        }
        _ = NSApplication.shared
        for (dark, width) in [(true, 300.0), (false, 300.0), (true, 480.0)] {
            let theme = AppTheme(catalog: ThemeCatalog.load(customDirectory: nil), systemIsDark: dark)
            let (controller, _) = makePanel(Self.sample(now: Date()), theme: theme)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 720), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let background = ThemedBackground(color: { $0.card })
            background.theme = theme
            window.contentView = background
            controller.view.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(controller.view)
            NSLayoutConstraint.activate([
                controller.view.leadingAnchor.constraint(equalTo: background.leadingAnchor),
                controller.view.trailingAnchor.constraint(equalTo: background.trailingAnchor),
                controller.view.topAnchor.constraint(equalTo: background.topAnchor),
                controller.view.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            ])
            try await settle { !controller.cards.isEmpty }
            let view = try XCTUnwrap(window.contentView)
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "\(output)/usage-panel-\(dark ? "dark" : "light")-\(Int(width)).png"))
        }
    }

    private func makePanel(_ reply: AgentUsageLimitsReply?, theme: AppTheme? = nil) -> (UsagePanelController, ModelFakeServer) {
        let theme = theme ?? AppTheme(systemIsDark: true)
        let identity = ServerId()
        let home = RepositoryDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        let server = ModelFakeServer(identity: identity, catalog: CatalogPage(server: identity, home: home.id, revision: 1, repositories: [home]))
        server.usageLimits = reply
        let controller = UsagePanelController(theme: theme) { _ in (server, nil) }
        controller.show(repository: (RepositoryId(), identity))
        return (controller, server)
    }

    private func settle(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition())
    }

    static func sample(now: Date) -> AgentUsageLimitsReply {
        AgentUsageLimitsReply(providers: [
            AgentUsageLimits(provider: .claude, providerId: "claude", plan: "Team", account: "leila.quist@example.net", windows: [
                .init(id: "five_hour", kind: .session, label: "Session", usedPercent: 1, windowDurationMinutes: 300,
                      resetsAt: now.addingTimeInterval(4 * 3600 + 53 * 60)),
                .init(id: "seven_day", kind: .weekly, label: "Weekly", usedPercent: 53, windowDurationMinutes: 10_080,
                      resetsAt: now.addingTimeInterval(4 * 86_400 + 22 * 3600)),
            ], checkedAt: now.addingTimeInterval(-7 * 60)),
            AgentUsageLimits(provider: .claude, providerId: "claude-side", providerName: "Side project", plan: "Pro",
                             account: "leila.quist@example.net", windows: [
                .init(id: "seven_day", kind: .weekly, label: "Weekly", usedPercent: 86, windowDurationMinutes: 10_080,
                      resetsAt: now.addingTimeInterval(3 * 86_400 + 12 * 3600)),
                .init(id: "five_hour", kind: .session, label: "Session", usedPercent: 40, windowDurationMinutes: 300,
                      resetsAt: now.addingTimeInterval(2 * 3600)),
            ], checkedAt: now.addingTimeInterval(-7 * 60)),
            AgentUsageLimits(provider: .codex, providerId: "codex", plan: "Plus", account: "leilaquist@example.com", windows: [
                .init(id: "secondary", kind: .weekly, label: "Weekly", usedPercent: 63, windowDurationMinutes: 10_080,
                      resetsAt: now.addingTimeInterval(2 * 86_400 + 4 * 3600)),
            ], checkedAt: now.addingTimeInterval(-6 * 60)),
            AgentUsageLimits(provider: .grok, providerId: "grok", failure: "Grok is not signed in. Run `grok login` and try again.",
                             checkedAt: now.addingTimeInterval(-6 * 60)),
        ])
    }
}
