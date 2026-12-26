import AppKit
import Network
import TabClient
import TabCore
import WebKit
import XCTest
@testable import TabApp

@MainActor
final class BrowserChromeTests: XCTestCase {
    private var folder: URL!
    private var host: TestBrowserHost!

    override func setUp() async throws {
        folder = URL(fileURLWithPath: "/tmp/tab-browser-chrome").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        host = TestBrowserHost(root: folder.appendingPathComponent("profiles"))
    }

    override func tearDown() async throws {
        host.panes.removeAll()
        host = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func pane(_ url: String? = nil) throws -> BrowserPaneController {
        let pane = try host.openBrowserPane(url: url, profile: nil, repository: nil, beside: nil, newTab: false, edge: nil, anchor: nil)
        pane.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        pane.view.layoutSubtreeIfNeeded()
        return pane
    }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, until holds: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !holds() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func write(_ name: String, _ html: String) throws -> URL {
        let file = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try html.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    // MARK: Memory Saver

    func testMemorySaverKeepsEveryPageStillInUse() {
        let idle: TimeInterval = 4 * 3600
        let old = BrowserPageUse(hiddenFor: idle + 1)
        XCTAssertNil(old.reasonToKeep(idle: idle))
        func reason(_ change: (inout BrowserPageUse) -> Void) -> BrowserPageUse.Reason? {
            var use = old
            change(&use)
            return use.reasonToKeep(idle: idle)
        }
        XCTAssertEqual(reason { $0.hiddenFor = idle - 1 }, .recent)
        XCTAssertEqual(reason { $0.visible = true }, .visible)
        XCTAssertEqual(reason { $0.media = true }, .media)
        XCTAssertEqual(reason { $0.downloading = true }, .download)
        XCTAssertEqual(reason { $0.agentActing = true }, .agent)
        XCTAssertEqual(reason { $0.agentIdleFor = 60 }, .agent)
        XCTAssertNil(reason { $0.agentIdleFor = idle + 1 })
        XCTAssertEqual(reason { $0.dialog = true }, .dialog)
        XCTAssertEqual(reason { $0.edited = true }, .editedForm)
        XCTAssertEqual(reason { $0.submitted = true }, .submittedForm)
        XCTAssertEqual(reason { $0.localFile = true }, .localFile)
        XCTAssertEqual(reason { $0.unsentNotes = true }, .notes)
        XCTAssertEqual(BrowserSettings(memorySaverHours: 0).memorySaverDelay, nil)
    }

    func testAnUnloadedPageComesBackAndAnEditedOneStays() async throws {
        let server = try PageServer(pages: ["/": "<title>Kept</title><input id='name'>"])
        defer { server.stop() }
        let pane = try pane(server.url)
        try await wait("load") { pane.page.title == "Kept" && !pane.page.loading }
        _ = try await pane.run("document.querySelector('input').dispatchEvent(new Event('input', { bubbles: true })); return null;")
        try await wait("edit") { pane.memory.edited }
        pane.memory.hiddenSince = ProcessInfo.processInfo.systemUptime - 5 * 3600
        await pane.saveMemory()
        XCTAssertNotNil(pane.webView, "typed text would be lost")

        pane.reload()
        try await wait("reload") { !pane.memory.edited && !pane.page.loading }
        await pane.saveMemory()
        XCTAssertNil(pane.webView)
        XCTAssertEqual(pane.pageTitle, "Kept")
        XCTAssertEqual(pane.state.url, server.url)
        pane.apply(settings: BrowserSettings())
        XCTAssertNil(pane.webView, "a settings change doesn't wake it")
        let requests = server.requests
        XCTAssertNotNil(pane.ensureWebView())
        try await wait("return") { !pane.page.loading && pane.page.title == "Kept" && pane.webView?.url?.absoluteString == server.url }
        XCTAssertGreaterThanOrEqual(server.requests, requests)
    }

    // MARK: Local files

    func testFileScopeStaysInTheFilesFolder() throws {
        let page = try write("site/index.html", "<p>Page</p>")
        let secret = try write("secret.html", "secret")
        _ = try write("site-other/a.html", "other")
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("site/link.html"), withDestinationURL: secret)
        let scope = try XCTUnwrap(BrowserFileScope(page))
        XCTAssertTrue(scope.allows(folder.appendingPathComponent("site/sub/b.html")))
        XCTAssertFalse(scope.allows(secret))
        XCTAssertFalse(scope.allows(folder.appendingPathComponent("site/../secret.html")))
        XCTAssertFalse(scope.allows(try XCTUnwrap(URL(string: "file://\(folder.path)/site/%2e%2e/secret.html"))))
        XCTAssertFalse(scope.allows(folder.appendingPathComponent("site-other/a.html")))
        XCTAssertFalse(scope.allows(folder.appendingPathComponent("site/link.html")))
        XCTAssertFalse(scope.allows(try XCTUnwrap(URL(string: "file://elsewhere\(page.path)"))))
        XCTAssertNil(BrowserFileScope(folder))
        XCTAssertNil(BrowserFileScope(try write("site/data.txt", "text")))
        XCTAssertNil(BrowserFileScope.file(typed: "example.com/index.html"))
        XCTAssertEqual(BrowserFileScope.file(typed: page.path)?.path, page.path)
    }

    func testOnlyTheUserOpensFilesAndTheWebNeverSharesTheirWebView() async throws {
        let file = try write("site/index.html", "<title>Local</title>")
        let server = try PageServer(pages: ["/": "<title>Web</title>"])
        defer { server.stop() }

        let saved = try pane(file.absoluteString)
        XCTAssertNil(saved.fileScope, "a saved address the user never opened")
        XCTAssertNotNil(saved.page.error)

        let web = try pane(server.url)
        try await wait("web") { web.page.title == "Web" && !web.page.loading }
        _ = try await web.run("location.href = \(BrowserScripts.literal(file.absoluteString)); return null;")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(web.webView?.url?.absoluteString, server.url)

        let first = web.webView
        web.submit(file.absoluteString)
        try await wait("file") { web.page.title == "Local" && !web.page.loading }
        XCTAssertFalse(web.webView === first)
        XCTAssertNotNil(web.fileScope)
        let local = web.webView
        _ = try? await web.run("location.href = \(BrowserScripts.literal(server.url)); return null;")
        try await wait("back on the web") { web.page.title == "Web" && !web.page.loading }
        XCTAssertNil(web.fileScope)
        XCTAssertFalse(web.webView === local)
        XCTAssertNotNil(try pane(file.absoluteString).fileScope, "a restored pane shows the file the user opened")
    }

    // MARK: Zoom and sizes

    func testZoomIsKeptPerSitePortAndServer() async throws {
        XCTAssertEqual(BrowserSiteDisplayStore.key(for: "https://Example.com/a?b", server: nil), "example.com")
        XCTAssertEqual(BrowserSiteDisplayStore.key(for: "http://localhost:3000/", server: .local), "localhost:3000")
        XCTAssertNotEqual(BrowserSiteDisplayStore.key(for: "http://localhost:3000/", server: ServerId()),
                          BrowserSiteDisplayStore.key(for: "http://localhost:3000/", server: ServerId()))
        XCTAssertNil(BrowserSiteDisplayStore.key(for: "about:blank", server: nil))

        let one = try PageServer(pages: ["/": "<title>One</title>"]), two = try PageServer(pages: ["/": "<title>Two</title>"])
        defer { one.stop(); two.stop() }
        let pane = try pane(one.url)
        try await wait("one") { pane.page.title == "One" && !pane.page.loading }
        pane.zoomIn()
        pane.load(two.url)
        try await wait("two") { pane.page.title == "Two" && !pane.page.loading }
        XCTAssertEqual(pane.zoom, 1)
        // A fixed size has its own zoom, which isn't the site's.
        pane.setViewport(CGSize(width: 1600, height: 600), fits: true)
        XCTAssertLessThan(pane.zoom, 0.51)
        XCTAssertEqual(pane.webView?.bounds.width ?? 0, 1600 * pane.zoom, accuracy: 1)
        pane.setViewport(CGSize(width: 1600, height: 600))
        XCTAssertEqual(pane.webView?.frame.minX, 0, "a page wider than the pane shows from its left edge")
        pane.setViewport(nil)
        XCTAssertEqual(pane.zoom, 1)
        let again = try self.pane(one.url)
        try await wait("one again") { again.page.title == "One" && !again.page.loading }
        XCTAssertEqual(again.zoom, 1.1, accuracy: 0.001)
    }

    func testFitToWidthShrinksAWidePage() async throws {
        let server = try PageServer(pages: ["/": "<title>Wide</title><body style='margin:0'><div style='width:1600px;height:10px'></div>"])
        defer { server.stop() }
        let pane = try pane(server.url)
        try await wait("load") { pane.page.title == "Wide" && !pane.page.loading }
        pane.toggleFitWidth()
        try await wait("fit") { pane.zoom < 0.52 && pane.zoom > 0.45 }
        pane.toggleFitWidth()
        XCTAssertEqual(pane.zoom, 1)
    }

    // MARK: Agents

    func testAgentPresenceTakesNoClicks() throws {
        let presence = BrowserAgentPresence(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        presence.agentUsed()
        presence.point(at: NSPoint(x: 50, y: 50))
        XCTAssertTrue(presence.showsBadge)
        XCTAssertNil(presence.hitTest(NSPoint(x: 50, y: 50)))
    }

    // MARK: Downloads

    func testDownloadsShowInTheShelfFinishQuarantinedAndCancelCleanly() async throws {
        let server = try PageServer(pages: ["/": "<title>Files</title><a id='a' download href='/a.bin'>a</a><a id='b' download href='/slow.bin'>b</a>",
                                            "/a.bin": String(repeating: "x", count: 5000)], slow: "/slow.bin")
        defer { server.stop() }
        let pane = try pane(server.url)
        pane.downloadFolder = folder
        // An agent's downloads go without the question a user's asks.
        pane.beginAgentControl()
        try await wait("load") { pane.page.title == "Files" && !pane.page.loading }
        _ = try await pane.run("document.querySelector('#a').click(); return null;")
        try await wait("download") { pane.downloads.items.first?.state == .done }
        let file = try XCTUnwrap(pane.downloads.items.first?.file)
        XCTAssertEqual(try Data(contentsOf: file).count, 5000)
        XCTAssertNotNil(try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties)
        XCTAssertFalse(pane.downloadShelf.isHidden)

        _ = try await pane.run("document.querySelector('#b').click(); return null;")
        try await wait("slow download") { pane.downloads.items.count == 2 && pane.downloads.items[0].received > 0 }
        let slow = pane.downloads.items[0]
        XCTAssertTrue(pane.pageUse.downloading)
        pane.downloads.dismiss(slow)
        XCTAssertEqual(pane.downloads.items.count, 2, "a running download can't be dismissed")
        pane.downloadShelf.onCancel?(slow)
        XCTAssertEqual(slow.state, .cancelled)
        XCTAssertFalse(pane.pageUse.downloading)
        try await wait("partial file removed") { !FileManager.default.fileExists(atPath: slow.file.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        for item in pane.downloads.items { pane.downloadShelf.onDismiss?(item) }
        XCTAssertTrue(pane.downloadShelf.isHidden)
    }

    // MARK: History and cookies

    func testHistoryDeletesAndClearsByTime() throws {
        let store = BrowserHistoryStore(file: folder.appendingPathComponent("history.json"))
        let now = Date()
        store.recordVisit(url: "https://old.dev/", title: "Old page", at: now.addingTimeInterval(-7200))
        store.recordVisit(url: "https://new.dev/", title: "New page", at: now)
        store.recordVisit(url: "https://gone.dev/", title: "Gone", at: now.addingTimeInterval(-7300))
        store.merge([BrowserHistoryEntry(url: "https://new.dev/", visitCount: 0, lastVisit: now, bookmarked: true)])
        XCTAssertEqual(store.visits(matching: "page dev").map(\.url), ["https://new.dev/", "https://old.dev/"])
        store.remove(["https://gone.dev/"])
        store.clear(since: now.addingTimeInterval(-3600))
        XCTAssertEqual(store.visits(matching: "").map(\.url), ["https://old.dev/"])
        XCTAssertTrue(store.entries.contains { $0.url == "https://new.dev/" && $0.bookmarked }, "bookmarks stay")
        XCTAssertEqual(BrowserHistoryStore(file: store.file).entries.count, 2)
    }

    func testCookieImportTakesOnlyTheSitesAsked() throws {
        func cookie(_ domain: String) -> ImportedCookie { ImportedCookie(name: "a", value: "b", domain: domain) }
        let scope = try BrowserCookieScope(typed: "https://www.GitHub.com/login, gist.example.org")
        XCTAssertEqual(scope.sites, ["github.com", "gist.example.org"])
        for domain in ["github.com", ".github.com", "www.github.com", "api.github.com", "gist.example.org", ".example.org"] {
            XCTAssertTrue(scope.includes(cookie(domain)), domain)
        }
        for domain in ["notgithub.com", ".notgithub.com", "github.com.evil.dev", "example.org", ".org", "other.example.org", ""] {
            XCTAssertFalse(scope.includes(cookie(domain)), domain)
        }
        for text in ["", "com", "github.com, com", "ftp://a.com"] {
            XCTAssertThrowsError(try BrowserCookieScope(typed: text), text)
        }
    }
}

/// Serves fixed pages on a free loopback port.
private final class PageServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "page-server")
    private let pages: [String: String]
    private let lock = NSLock()
    private var count = 0

    var requests: Int { lock.withLock { count } }
    var url: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/" }

    init(pages: [String: String], slow: String? = nil) throws {
        self.pages = pages
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                self.lock.withLock { self.count += 1 }
                if path == slow {
                    // Starts a large file and never finishes it.
                    let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 50000000\r\n\r\n"
                    connection.send(content: Data(head.utf8) + Data(count: 2_000_000), completion: .idempotent)
                    return
                }
                let page = self.pages[path]
                let body = Data((page ?? "").utf8)
                let head = "HTTP/1.1 \(page == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: text/html\r\n"
                    + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw BrowserScripts.Failure("the page server didn't start") }
    }

    func stop() { listener.cancel() }
}
