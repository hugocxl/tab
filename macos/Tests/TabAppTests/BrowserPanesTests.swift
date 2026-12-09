import AppKit
import TabClient
import TabCore
import TabProtocol
import XCTest
@testable import TabApp

@MainActor
final class BrowserPanesTests: XCTestCase {
    private func model(repositories: [RepositoryDescriptor] = []) async throws -> AppModel {
        let identity = ServerId()
        let home = RepositoryDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        let server = ModelFakeServer(identity: identity, catalog: CatalogPage(
            server: identity, home: home.id, revision: 1, repositories: [home] + repositories
        ))
        let model = ModelFixtures.model(try ModelFixtures.profile(), server: server)
        model.start()
        let ready = await ModelFixtures.wait { model.state.serverIdentity(.local) != nil }
        XCTAssertTrue(ready)
        return model
    }

    func testSettingsReachEveryRegisteredControllerAndCreationPersistsResolvedDefaults() async throws {
        let model = try await model()
        defer { model.connection(.local)?.disconnect() }
        let profile = try model.browserProfiles.add(named: "Work")
        let controllers = (0..<2).map { _ in
            BrowserPaneController(tabId: PaneId().description, state: BrowserPane(), host: model)
        }
        var settings = model.settings
        settings.browser.defaultProfile = profile.id
        settings.browser.homePage = "localhost:3000/start"
        settings.browser.enabled = false
        model.apply(settings: settings)
        XCTAssertEqual(model.browserProfiles.defaultProfileId, profile.id)
        XCTAssertTrue(controllers.allSatisfy { !$0.perform(.browserZoomIn) })
        XCTAssertNil(model.openBrowser(select: false))
        XCTAssertThrowsError(try model.openBrowserPane(url: nil, profile: nil, repository: nil, beside: nil, newTab: false)) {
            XCTAssertEqual($0.localizedDescription, "the built-in browser is disabled")
        }
        settings.browser.enabled = true
        model.apply(settings: settings)
        XCTAssertTrue(controllers.allSatisfy { $0.perform(.browserZoomIn) })
        let pane = try XCTUnwrap(model.openBrowser(select: false))
        let saved = BrowserPane(url: "http://localhost:3000/start", profile: profile.id)
        XCTAssertEqual(model.state.browser(pane), saved)
        let explicit = try XCTUnwrap(model.openBrowser(url: "about:blank", profile: "wOrK", select: false))
        XCTAssertEqual(model.state.browser(explicit), BrowserPane(url: "about:blank", profile: profile.id))
        XCTAssertNil(model.openBrowser(profile: "missing", select: false))
        let builtIn = try await model.browserAutomation.handle(command: "open", args: [
            "profile": .string("Default"), "url": .string("about:blank"),
        ])
        let builtInPane = try XCTUnwrap(builtIn.string.flatMap { PaneId($0) })
        XCTAssertEqual(model.state.browser(builtInPane)?.profile, "")
        model.saveNow()
        settings.browser.defaultProfile = ""
        settings.browser.homePage = ""
        model.apply(settings: settings)
        let restored = AppModel(dirs: model.dirs)
        XCTAssertEqual(restored.state.browser(pane), saved)
    }

    func testTargetResolutionMatchesNamesIDsCanonicalPathsFamiliesAndErrors() async throws {
        let root = URL(fileURLWithPath: try ModelFixtures.folder("targets")).resolvingSymlinksInPath().path
        let web = RepositoryDescriptor(directory: ServerPath(root + "/web"), name: "web")
        let api = RepositoryDescriptor(directory: ServerPath(root + "/api"), name: "api")
        let webFeature = RepositoryDescriptor(directory: ServerPath(root + "/web-feature"), name: "feature", kind: .worktree, parentId: web.id)
        let apiFeature = RepositoryDescriptor(directory: ServerPath(root + "/api-feature"), name: "feature", kind: .worktree, parentId: api.id)
        let duplicate = RepositoryDescriptor(directory: ServerPath(root + "/duplicate"), name: "web")
        for repository in [web, api, webFeature, apiFeature, duplicate] {
            try FileManager.default.createDirectory(atPath: repository.directory.rawValue, withIntermediateDirectories: true)
            if repository.kind == .worktree {
                try Data("gitdir: ../repo/.git/worktrees/feature\n".utf8)
                    .write(to: URL(fileURLWithPath: repository.directory.rawValue + "/.git"))
            }
        }
        let model = try await model(repositories: [web, api, webFeature, apiFeature, duplicate])
        defer { model.connection(.local)?.disconnect() }
        model.selectRepository(webFeature.id)
        XCTAssertEqual(try model.browserRepository(repository: nil, worktree: nil), webFeature.id)
        XCTAssertEqual(try model.browserRepository(repository: api.id.description, worktree: nil), api.id)
        XCTAssertEqual(try model.browserRepository(repository: nil, worktree: "feature"), webFeature.id)
        XCTAssertEqual(try model.browserRepository(repository: "api", worktree: "feature"), apiFeature.id)
        XCTAssertEqual(try model.browserRepository(repository: nil, worktree: "api-feature"), apiFeature.id)
        XCTAssertEqual(try model.browserRepository(repository: webFeature.id.description, worktree: nil), webFeature.id)
        XCTAssertEqual(try model.browserRepository(repository: "api", worktree: "api"), api.id)
        let link = URL(fileURLWithPath: root + "/alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: api.directory.rawValue))
        XCTAssertEqual(try model.browserRepository(repository: api.directory.rawValue, worktree: nil), api.id)
        XCTAssertEqual(try model.browserRepository(repository: link.path, worktree: nil), api.id)
        func fails(_ repository: String?, _ worktree: String?, _ message: String) {
            XCTAssertThrowsError(try model.browserRepository(repository: repository, worktree: worktree)) {
                XCTAssertEqual($0.localizedDescription, message)
            }
        }
        fails("nope", nil, "no repository named 'nope'")
        fails("web", nil, "repository 'web' is ambiguous; pass its ID")
        fails(web.id.description, "missing", "no worktree named 'missing'")
        model.selectRepository(model.state.home.id)
        fails(nil, "feature", "worktree 'feature' is ambiguous across repositories; pass --repo to disambiguate")
        XCTAssertEqual(try model.browserRepository(repository: nil, worktree: apiFeature.id.description), apiFeature.id)
        model.renameRepository(web.id, to: "feature")
        fails(web.id.description, "feature", "worktree 'feature' is ambiguous; pass its ID")
    }

    func testCLIBrowsersOpenAsHomeTabsBesideTheCallerOrInTheBackgroundOfARepository() async throws {
        let model = try await model()
        defer { model.connection(.local)?.disconnect() }
        let background = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("background")))
        model.selectRepository(model.state.home.id)
        let homeTabs = model.state.home.tabs.count
        let tab = try model.openBrowserPane(url: "about:blank", profile: nil, repository: nil, beside: nil, newTab: true)
        XCTAssertEqual(model.activePane?.description, tab.tabId)
        XCTAssertEqual(model.state.home.tabs.count, homeTabs + 1)

        let scoped = try model.openBrowserPane(url: "about:blank", profile: nil, repository: background.description,
                                               beside: nil, newTab: false)
        XCTAssertEqual(model.activePane?.description, tab.tabId)
        XCTAssertEqual(model.state.paneRepository(try XCTUnwrap(PaneId(scoped.tabId))), background)

        let agent = try XCTUnwrap(model.newAgent(in: model.state.home.id))
        let session = try XCTUnwrap(model.state.pane(agent)?.content.activitySession)
        let beside = try model.openBrowserPane(url: "about:blank", profile: nil, repository: nil, beside: session,
                                               newTab: false)
        XCTAssertEqual(model.state.neighbor(of: agent, .right)?.description, beside.tabId)
        XCTAssertEqual(model.activePane?.description, beside.tabId)

        // The browsers in the agent's tab are the ones its commands may mean.
        XCTAssertEqual(model.browserTabs(near: session), [beside.tabId])
        XCTAssertEqual(model.browserTabs(near: SessionId()), [])

        // A page the agent drives opens its windows beside it, reported, without taking focus.
        model.focusPane(agent)
        beside.agent.acting += 1
        let popup = try XCTUnwrap(model.openBrowserPane(url: "https://popup.example.test/", profile: "", from: beside))
        beside.agent.acting -= 1
        XCTAssertEqual(model.state.neighbor(of: try XCTUnwrap(PaneId(beside.tabId)), .right)?.description, popup)
        XCTAssertEqual(model.activePane, agent)
        XCTAssertEqual(Set(model.browserTabs(near: session)), [beside.tabId, popup])
    }

    func testCatalogMenuAndPaletteActionsReachTheBrowserController() async throws {
        let model = try await model()
        defer { model.connection(.local)?.disconnect() }
        let pane = try XCTUnwrap(model.openBrowser(url: "about:blank"))
        let browser = try XCTUnwrap((model.controller(for: pane) as? BrowserPaneContent)?.controller)
        let actions = Actions(model: model)
        XCTAssertTrue(actions.perform(.browserZoomIn))
        XCTAssertGreaterThan(browser.zoom, 1)
        XCTAssertTrue(actions.perform(.browserZoomReset))
        XCTAssertEqual(browser.zoom, 1)
        XCTAssertTrue(actions.perform(.decreaseFontSize))
        XCTAssertLessThan(browser.zoom, 1)
    }
}
