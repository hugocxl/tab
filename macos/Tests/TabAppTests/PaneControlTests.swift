import AppKit
import TabClient
import TabCore
import TabProtocol
import XCTest
@testable import TabApp

/// What an agent's `tab pane` commands do to the window: they act on the pane
/// they name and no other, and the agent's own pane or tab closes only after
/// the agent hears back.
@MainActor
final class PaneControlTests: XCTestCase {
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

    private func panes(_ reply: AppReply) throws -> [JSONValue] {
        guard case .ok(let value) = reply, case .array(let tabs)? = value["tabs"], tabs.count == 1,
              case .array(let panes)? = tabs[0]["panes"] else { throw ModelError("not one tab: \(reply)") }
        return panes
    }

    func testAnAgentListsPlacesResizesAndClosesThePanesBesideIt() async throws {
        let model = try await model()
        defer { model.connection(.local)?.disconnect() }
        let handler = AppSocketHandler(model: model)
        let repository = try XCTUnwrap(model.addRepository(try ModelFixtures.folder("app")))
        let agent = try XCTUnwrap(model.newAgent(in: repository))
        let session = try XCTUnwrap(model.state.pane(agent)?.content.activitySession)
        func control(_ action: AppPaneControl.Action, pane: String? = nil, other: String? = nil, edge: Direction? = nil,
                     percent: Int? = nil, axis: Axis? = nil) async -> AppReply {
            await handler.handle(.pane(AppPaneControl(action, pane: pane, other: other, edge: edge, percent: percent,
                                                      axis: axis, caller: session)))
        }

        // "Open the page below me", then "and one on the right".
        let below = try model.openBrowserPane(url: "about:blank", profile: nil, repository: nil, beside: session,
                                              newTab: false, edge: .down, anchor: nil)
        let right = try model.openBrowserPane(url: "about:blank", profile: nil, repository: nil, beside: session,
                                              newTab: false, edge: .right, anchor: "self")
        XCTAssertEqual(model.state.neighbor(of: agent, .down)?.description, below.tabId)
        XCTAssertEqual(model.state.neighbor(of: agent, .right)?.description, right.tabId)
        XCTAssertThrowsError(try model.openBrowserPane(url: nil, profile: nil, repository: nil, beside: session,
                                                       newTab: false, edge: nil, anchor: "nowhere"))

        let listed = try panes(await control(.list))
        XCTAssertEqual(listed.map { $0["id"]?.string }, [agent.description, right.tabId, below.tabId])
        XCTAssertEqual(listed.map { $0["kind"]?.string }, ["agent", "browser", "browser"])
        XCTAssertEqual(listed.map { $0["position"]?.string }, ["top left", "top right", "bottom"])
        XCTAssertEqual(listed[0]["flags"]?.string, "self")
        XCTAssertEqual(listed[0]["session"]?.string, session.description)

        // "Put that one below the other page", "make me 70% wide", "swap them back".
        let moved = await control(.move, pane: "right", other: below.tabId, edge: .down)
        XCTAssertEqual(moved, .ok(.bool(true)))
        XCTAssertEqual(model.state.neighbor(of: try XCTUnwrap(PaneId(below.tabId)), .down)?.description, right.tabId)
        let grown = await control(.resize, pane: "self", percent: 70, axis: .vertical)
        XCTAssertEqual(grown, .ok(.bool(true)))
        let resized = try panes(await control(.list))
        XCTAssertEqual(resized.first { $0["id"]?.string == agent.description }?["height"], .int(70))
        let swapped = await control(.swap, pane: below.tabId, other: right.tabId)
        XCTAssertEqual(swapped, .ok(.bool(true)))
        XCTAssertEqual(model.state.neighbor(of: agent, .down)?.description, right.tabId)

        // The pane the agent names closes, and only that one.
        guard case .failed = await control(.move, pane: "self", other: "self", edge: .left) else {
            return XCTFail("moved a pane beside itself")
        }
        let closed = await control(.close, pane: String(below.tabId.prefix(8)))
        XCTAssertEqual(closed, .ok(.bool(true)))
        XCTAssertNil(model.state.pane(try XCTUnwrap(PaneId(below.tabId))))
        XCTAssertNotNil(model.state.pane(agent))
        XCTAssertNotNil(model.state.pane(try XCTUnwrap(PaneId(right.tabId))))
        guard case .failed(let message) = await control(.focus, pane: below.tabId) else { return XCTFail("focused a closed pane") }
        XCTAssertTrue(message.contains("no pane is named"))

        // Outside any pane, the list is the tab on screen and every tab with --all.
        let outside = await handler.handle(.pane(AppPaneControl(.list)))
        XCTAssertEqual(try panes(outside).count, 2)
        guard case .ok(let all) = await handler.handle(.pane(AppPaneControl(.list, all: true))),
              case .array(let tabs)? = all["tabs"] else { return XCTFail("no tabs") }
        XCTAssertEqual(tabs.count, model.state.repositories.flatMap(\.tabs).count)

        // "Close yourself": the reply comes first, then the agent's pane goes.
        let tab = try XCTUnwrap(model.tab(holding: agent))
        let own = await control(.close, pane: "self")
        XCTAssertEqual(own, .ok(.bool(true)))
        let ownGone = await ModelFixtures.wait { model.state.pane(agent) == nil }
        XCTAssertTrue(ownGone)
        XCTAssertNotNil(model.state.pane(try XCTUnwrap(PaneId(right.tabId))))

        // "Close that tab", by the start of its ID: the rest of its panes go.
        guard case .failed = await control(.closeTab, pane: "nowhere") else { return XCTFail("closed an unnamed tab") }
        let closedTab = await handler.handle(.pane(AppPaneControl(.closeTab, pane: String(tab.id.description.prefix(8)))))
        XCTAssertEqual(closedTab, .ok(.bool(true)))
        XCTAssertNil(model.state.pane(try XCTUnwrap(PaneId(right.tabId))))
    }

    func testPaneListAndHostsIncludeRemoteServersAndFilterByHost() async throws {
        let localIdentity = ServerId()
        let localHome = RepositoryDescriptor.home(directory: ServerPath(NSHomeDirectory()))
        let localServer = ModelFakeServer(identity: localIdentity, catalog: CatalogPage(
            server: localIdentity, home: localHome.id, revision: 1, repositories: [localHome]
        ))

        let remoteServerId = ServerId()
        let remoteEntry = ServerEntry(id: remoteServerId, name: "MacBook Air M2", kind: .tab, ssh: "macbook-air-m2")
        let sshEntry = ServerEntry(id: ServerId(), name: "Mac Mini i5", kind: .ssh, ssh: "mac-mini-i5")
        let remoteIdentity = ServerId()
        let remoteHome = RepositoryDescriptor.home(directory: ServerPath("/Users/hugo"))
        let remoteRepo = RepositoryDescriptor(id: RepositoryId(), directory: ServerPath("/Users/hugo/repos/vitruve"),
                                              name: "vitruve")
        let remoteSession = SessionId()
        let remoteTab = Tab(pane: Pane(content: .agent(session: remoteSession, provider: .claude)))
        let remoteServer = ModelFakeServer(identity: remoteIdentity, catalog: CatalogPage(
            server: remoteIdentity, home: remoteHome.id, revision: 1, repositories: [remoteHome, remoteRepo]
        ))
        remoteServer.tabSnapshot = TabsSnapshot(revision: 1, applied: [], repositories: [
            RepositoryTabs(repository: remoteRepo.id, tabs: [remoteTab]),
        ])

        let dirs = try ModelFixtures.profile()
        var settings = Settings()
        settings.servers = [remoteEntry, sshEntry]
        try JSONEncoder().encode(settings).write(to: dirs.settings)

        let model = AppModel(dirs: dirs, theme: AppTheme(systemIsDark: true)) { id, _ in
            if id.isLocal { return FakeConnector(server: localServer) }
            if id == remoteServerId { return FakeConnector(server: remoteServer) }
            return nil
        }
        defer {
            model.connection(.local)?.disconnect()
            model.connection(remoteServerId)?.disconnect()
        }
        model.start()
        let ready = await ModelFixtures.wait {
            model.state.serverIdentity(.local) != nil
                && model.state.repository(remoteRepo.id)?.tabs.contains(where: { $0.id == remoteTab.id }) == true
        }
        XCTAssertTrue(ready)

        let handler = AppSocketHandler(model: model)
        guard case .ok(let hostsReply) = await handler.handle(.hosts),
              case .array(let hosts) = hostsReply else { return XCTFail("expected hosts array") }
        XCTAssertEqual(hosts.map { $0["kind"]?.string }, ["local", "tab", "ssh"])
        XCTAssertEqual(hosts[0]["host"]?.string, "local")
        XCTAssertEqual(hosts[0]["state"]?.string, "connected")
        XCTAssertEqual(hosts[1]["name"]?.string, "MacBook Air M2")
        XCTAssertEqual(hosts[1]["host"]?.string, "macbook-air-m2")
        XCTAssertEqual(hosts[1]["state"]?.string, "connected")
        XCTAssertEqual(hosts[2]["name"]?.string, "Mac Mini i5")
        XCTAssertEqual(hosts[2]["ssh"]?.string, "ssh mac-mini-i5")

        // All tabs include remote tabs tagged with their host and serverId.
        guard case .ok(let all) = await handler.handle(.pane(AppPaneControl(.list, all: true))),
              case .array(let allTabs)? = all["tabs"] else { return XCTFail("no tabs") }
        let foundRemote = allTabs.first { $0["id"]?.string == remoteTab.id.description }
        XCTAssertEqual(foundRemote?["host"]?.string, "macbook-air-m2")
        XCTAssertEqual(foundRemote?["hostName"]?.string, "MacBook Air M2")
        XCTAssertEqual(foundRemote?["serverId"]?.string, remoteServerId.description)
        XCTAssertEqual(foundRemote?["local"], .bool(false))
        if case .array(let remotePanes)? = foundRemote?["panes"] {
            XCTAssertEqual(remotePanes.first?["host"]?.string, "macbook-air-m2")
            XCTAssertEqual(remotePanes.first?["session"]?.string, remoteSession.description)
        } else {
            XCTFail("expected remote panes")
        }

        // Filtering by host accepts display name, SSH alias, ID prefix, or "local".
        for selector in ["MacBook Air M2", "macbook-air-m2", String(remoteServerId.description.prefix(8))] {
            guard case .ok(let filtered) = await handler.handle(.pane(AppPaneControl(.list, all: true, host: selector))),
                  case .array(let tabs)? = filtered["tabs"] else { return XCTFail("filtered \(selector) failed") }
            XCTAssertEqual(tabs.map { $0["id"]?.string }, [remoteTab.id.description], selector)
        }
        guard case .ok(let localOnly) = await handler.handle(.pane(AppPaneControl(.list, all: true, host: "local"))),
              case .array(let localTabs)? = localOnly["tabs"] else { return XCTFail("local filter failed") }
        XCTAssertFalse(localTabs.contains { $0["id"]?.string == remoteTab.id.description })
        XCTAssertTrue(localTabs.allSatisfy { $0["local"] == .bool(true) })

        guard case .failed(let missing) = await handler.handle(.pane(AppPaneControl(.list, all: true, host: "unknown"))) else {
            return XCTFail("expected missing host error")
        }
        XCTAssertTrue(missing.contains("no host is named"))
    }
}
