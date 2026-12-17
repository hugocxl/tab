import AppKit
import Darwin
import WebKit
import XCTest
@testable import TabApp

/// What keeps a page in the built-in browser from reaching this Mac: links
/// other apps open, a remote tab's loopback, downloads, icons and the
/// messages log capture posts.
@MainActor
final class BrowserHardeningTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("bsec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: External links

    func testPagesCannotOpenLocalFilesSharesScriptsOrTabLinks() throws {
        for blocked in ["file:///Applications/Calculator.app", "FILE:///etc/passwd", "smb://evil.example/share",
                        "afp://evil.example/x", "nfs://evil.example/x", "javascript:alert(1)", "tab://pane/new",
                        "tab-dev://x", "ftp://evil.example/x.dmg"] {
            XCTAssertEqual(BrowserPaneController.externalOpen(try XCTUnwrap(URL(string: blocked))), .blocked, blocked)
        }
        for direct in ["mailto:someone@example.com", "https://example.com", "http://example.com"] {
            XCTAssertEqual(BrowserPaneController.externalOpen(try XCTUnwrap(URL(string: direct))), .open, direct)
        }
        for asked in ["zoommtg://zoom.us/join?confno=1", "slack://open", "x-apple.systempreferences:com.apple.preference"] {
            XCTAssertEqual(BrowserPaneController.externalOpen(try XCTUnwrap(URL(string: asked))), .confirm, asked)
        }
    }

    // MARK: Remote loopback

    func testOnlyTheReservedNamesReachTheServersLoopback() {
        XCTAssertEqual(RemoteLoopback.serverHost("localhost.tab-remote"), "localhost")
        XCTAssertEqual(RemoteLoopback.serverHost("LOCALHOST.TAB-REMOTE."), "localhost")
        XCTAssertEqual(RemoteLoopback.serverHost("127.0.0.1.tab-remote"), "127.0.0.1")
        XCTAssertEqual(RemoteLoopback.serverHost("ip6-localhost.tab-remote"), "::1")
        for passed in ["evil.tab-remote", "10.0.0.1.tab-remote", "metadata.google.internal.tab-remote", "tab-remote"] {
            XCTAssertEqual(RemoteLoopback.serverHost(passed), passed)
            XCTAssertFalse(RemoteLoopback.isReserved(passed), passed)
        }
    }

    func testLoopbackIsRecognizedInEverySpelling() {
        for loopback in ["localhost", "LOCALHOST.", "app.localhost", "a.b.localhost.", "127.0.0.1", "127.1", "127.255.0.3",
                         "0x7f000001", "2130706433", "0177.0.0.1", "0.0.0.0", "0", "0.1.2.3", "::1", "[::1]", "::", "[::]",
                         "::ffff:127.0.0.1", "[::ffff:7f00:1]", "::ffff:0.0.0.0", "::127.0.0.1", "0:0:0:0:0:0:0:1",
                         "ip6-localhost", "::2"] {
            XCTAssertTrue(RemoteLoopback.isLoopbackHost(loopback), loopback)
        }
        for other in ["example.com", "localhost.tab-remote", "127.0.0.1.tab-remote", "notlocalhost", "localhost.example",
                      "128.0.0.1", "10.0.0.1", "2001:db8::1", "::ffff:8.8.8.8", "fe80::1", "", "deadbeef"] {
            XCTAssertFalse(RemoteLoopback.isLoopbackHost(other), other)
        }
        XCTAssertTrue(RemoteLoopback.isLoopback(URL(string: "http://127.0.0.2:8080/")!))
        XCTAssertTrue(RemoteLoopback.isLoopback(URL(string: "http://dev.localhost/")!))
    }

    func testTheProxyRefusesMetadataLinkLocalAndRawLoopback() {
        for refused in ["169.254.169.254", "169.254.0.1", "fe80::1", "[fe80::1%en0]", "febf::1", "fd00:ec2::254",
                        "[fd00:ec2::254]", "::ffff:169.254.169.254", "metadata.google.internal", "metadata.google.internal.",
                        "100.100.100.200", "localhost", "127.0.0.1", "::1", "0.0.0.0", "app.localhost"] {
            XCTAssertNil(ServerProxy.serverTarget(refused), refused)
        }
        XCTAssertEqual(ServerProxy.serverTarget("localhost.tab-remote"), "localhost")
        XCTAssertEqual(ServerProxy.serverTarget("127.0.0.1.tab-remote"), "127.0.0.1")
        XCTAssertEqual(ServerProxy.serverTarget("ip6-localhost.tab-remote"), "::1")
        XCTAssertEqual(ServerProxy.serverTarget("example.com"), "example.com")
        XCTAssertEqual(ServerProxy.serverTarget("10.0.0.5"), "10.0.0.5", "the server's LAN stays reachable")
        XCTAssertEqual(ServerProxy.serverTarget("evil.tab-remote"), "evil.tab-remote", "passed on as a name, not loopback")
    }

    func testFramesOfPublicPagesCannotReachEitherLoopback() throws {
        let reserved = try XCTUnwrap(URL(string: "http://localhost.tab-remote:3000/admin"))
        let publicPage = try XCTUnwrap(URL(string: "https://evil.example/"))
        let localPage = try XCTUnwrap(URL(string: "http://127.0.0.1.tab-remote:5173/"))
        XCTAssertTrue(RemoteLoopbackRules.blocksFrameNavigation(to: reserved, top: publicPage))
        XCTAssertTrue(RemoteLoopbackRules.blocksFrameNavigation(to: reserved, top: nil))
        XCTAssertFalse(RemoteLoopbackRules.blocksFrameNavigation(to: reserved, top: localPage))
        XCTAssertTrue(RemoteLoopbackRules.blocksFrameNavigation(to: try XCTUnwrap(URL(string: "http://127.0.0.1:22/")), top: localPage))
        XCTAssertFalse(RemoteLoopbackRules.blocksFrameNavigation(to: try XCTUnwrap(URL(string: "https://cdn.example/")), top: publicPage))
    }

    func testRemoteLoopbackRulesCompile() async throws {
        let store = try XCTUnwrap(WKContentRuleListStore(url: folder))
        let list: WKContentRuleList? = try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(forIdentifier: "test", encodedContentRuleList: RemoteLoopbackRules.json) { list, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: list) }
            }
        }
        XCTAssertNotNil(list)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(RemoteLoopbackRules.json.utf8)) as? [[String: Any]])
        XCTAssertEqual(rules.count, RemoteLoopbackRules.loopbackHosts.count + RemoteLoopbackRules.reservedHosts.count)
        let guarded = rules.compactMap { $0["trigger"] as? [String: Any] }.filter { $0["unless-top-url"] != nil }
        XCTAssertEqual(guarded.count, RemoteLoopbackRules.reservedHosts.count, "public pages can't load the server's loopback")
        XCTAssertFalse(RemoteLoopbackRules.json.contains("\"document\""), "navigations are decided by the pane")
    }

    // MARK: Downloads

    func testDownloadNamesCannotHideTheirTypeOrLeaveDownloads() throws {
        XCTAssertEqual(BrowserPaneController.sanitizedFileName("invoice\u{202E}fdp.exe"), "invoicefdp.exe")
        XCTAssertEqual(BrowserPaneController.sanitizedFileName("a\u{2066}b\u{2069}\u{200E}\u{200F}\u{061C}c.txt"), "abc.txt")
        XCTAssertEqual(BrowserPaneController.sanitizedFileName("re\u{0}port\n\r\t.pdf"), "report.pdf")
        XCTAssertEqual(BrowserPaneController.sanitizedFileName("/etc/passwd"), "-etc-passwd")
        XCTAssertEqual(BrowserPaneController.sanitizedFileName("a:b\\c"), "a-b-c")
        XCTAssertEqual(BrowserPaneController.sanitizedFileName(".."), "download..")
        XCTAssertEqual(BrowserPaneController.sanitizedFileName("\u{202E}"), "download")
        let long = BrowserPaneController.sanitizedFileName(String(repeating: "é", count: 400) + ".pdf")
        XCTAssertLessThanOrEqual(long.utf8.count, BrowserPaneController.maximumFileNameBytes)
        XCTAssertTrue(long.hasSuffix(".pdf"))

        for name in ["../../etc/passwd", "..", ".", "a/../../b", "\u{202E}..", String(repeating: "x", count: 1000)] {
            let destination = try XCTUnwrap(BrowserPaneController.downloadDestination(for: name, in: folder), name)
            XCTAssertEqual(destination.deletingLastPathComponent().path, folder.standardizedFileURL.path, name)
        }
    }

    func testADanglingLinkInDownloadsIsNeverWrittenThrough() throws {
        let link = folder.appendingPathComponent("report.pdf")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: folder.appendingPathComponent("elsewhere").path)
        XCTAssertEqual(BrowserPaneController.downloadDestination(for: "report.pdf", in: folder)?.lastPathComponent, "report 2.pdf")
    }

    // MARK: Agent scripts

    func testLogMessagesCountOnlyWithTheNonceWhileAnAgentDrives() {
        let agent = BrowserAgentState()
        let message: [String: Any] = ["kind": "console", "level": "log", "text": "hi", "url": "https://example.com"]
        func stamped(_ nonce: String) -> [String: Any] { message.merging(["nonce": nonce]) { $1 } }
        agent.receive(stamped(agent.logNonce))
        XCTAssertTrue(agent.console.isEmpty, "nobody drives the pane")
        agent.drive()
        agent.receive(message)
        agent.receive(stamped("guess"))
        agent.receive(stamped(String(agent.logNonce.dropLast())))
        agent.receive(["kind": "open", "nonce": 1])
        XCTAssertTrue(agent.console.isEmpty, "the page's own posts are dropped")
        XCTAssertEqual(agent.windowsRequested, 0)
        agent.receive(stamped(agent.logNonce))
        XCTAssertEqual(agent.console.map(\.text), ["hi"])
        XCTAssertNotEqual(BrowserAgentState().logNonce, agent.logNonce)
        XCTAssertEqual(agent.logNonce.count, 32)
    }

    func testAgentScriptsUseUnguessableTokens() {
        let nonce = BrowserAgentScripts.makeNonce()
        let script = BrowserAgentScripts.logCapture(nonce: nonce)
        XCTAssertTrue(script.contains("const NONCE = \"\(nonce)\";"))
        XCTAssertFalse(script.contains("__TAB_NONCE__"))
        XCTAssertFalse(script.contains("window.NONCE"))
        XCTAssertFalse(script.contains("Math.random"))
        XCTAssertFalse(BrowserAgentScripts.runtime.contains("Math.random"))
        XCTAssertTrue(BrowserAgentScripts.runtime.contains("crypto.getRandomValues"))
    }

    func testElementPickerRunsApartFromThePagesScripts() {
        XCTAssertTrue(BrowserPaneController.pickerWorld === WKContentWorld.defaultClient)
        XCTAssertFalse(BrowserPaneController.pickerWorld === WKContentWorld.page)
    }

    // MARK: Favicons

    func testFaviconsAreKeptPerProfileAndNetworkAndBounded() {
        let cache = BrowserFavicons(limit: 2)
        let href = "https://example.com/favicon.ico"
        let work = BrowserFavicons.key(profile: "work", server: nil, href: href)
        let personal = BrowserFavicons.key(profile: "", server: nil, href: href)
        let remote = BrowserFavicons.key(profile: "work", server: "server-1", href: href)
        XCTAssertEqual(Set([work, personal, remote]).count, 3)
        cache.store(NSImage(), for: work)
        XCTAssertNil(cache.image(for: personal))
        XCTAssertNil(cache.image(for: remote))
        cache.store(NSImage(), for: personal)
        XCTAssertNotNil(cache.image(for: work))
        cache.store(NSImage(), for: remote)
        XCTAssertEqual(cache.count, 2)
        XCTAssertNil(cache.image(for: personal), "the least recently used goes first")
        XCTAssertNotNil(cache.image(for: work))
        XCTAssertNotNil(cache.image(for: remote))
    }

    func testFaviconsGoOnlyToTheWebAndNeverToThisMacFromARemoteTab() throws {
        func allows(_ url: String, remote: Bool) throws -> Bool { BrowserFavicons.allows(try XCTUnwrap(URL(string: url)), remote: remote) }
        XCTAssertFalse(try allows("file:///etc/passwd", remote: false))
        XCTAssertFalse(try allows("data:image/png;base64,AA", remote: false))
        XCTAssertTrue(try allows("http://localhost:3000/favicon.ico", remote: false))
        XCTAssertFalse(try allows("http://localhost:3000/favicon.ico", remote: true))
        XCTAssertFalse(try allows("http://127.1/favicon.ico", remote: true))
        XCTAssertFalse(try allows("http://[::1]/favicon.ico", remote: true))
        XCTAssertTrue(try allows("http://localhost.tab-remote:3000/favicon.ico", remote: true))
        XCTAssertTrue(try allows("https://example.com/favicon.ico", remote: true))

        let session = BrowserFavicons.session(remote: true, proxy: nil, base: .ephemeral)
        defer { session.invalidateAndCancel() }
        let configuration = session.configuration
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCache)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, BrowserFavicons.timeout)
        let guardian = try XCTUnwrap(session.delegate as? GuardedFetch.RedirectGuard)
        XCTAssertFalse(redirect(guardian, to: "http://127.0.0.1/favicon.ico"))
        XCTAssertFalse(redirect(guardian, to: "file:///etc/passwd"))
        XCTAssertTrue(redirect(guardian, to: "https://cdn.example.com/icon.png"))
    }

    func testFaviconDownloadsStopAtTheirLimit() async throws {
        StubProtocol.bodies = ["/small": Data(count: 1024), "/large": Data(count: BrowserFavicons.maximumBytes + 1)]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let session = BrowserFavicons.session(remote: false, proxy: nil, base: configuration)
        defer { session.invalidateAndCancel() }
        let small = await BrowserFavicons.fetch(try XCTUnwrap(URL(string: "https://stub.test/small")), session: session, remote: false)
        XCTAssertEqual(small?.count, 1024)
        let large = await BrowserFavicons.fetch(try XCTUnwrap(URL(string: "https://stub.test/large")), session: session, remote: false)
        XCTAssertNil(large)
    }

    // MARK: Import

    func testImportedDatabasesAreCopiedIntoAPrivateFolder() throws {
        let database = folder.appendingPathComponent("Cookies")
        FileManager.default.createFile(atPath: database.path, contents: Data())
        let reader = try SQLiteReader(copying: database)
        var info = stat()
        XCTAssertEqual(stat(reader.folder.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }
}

/// Runs `guardian`'s redirect decision for a redirect to `target`.
func redirect(_ guardian: GuardedFetch.RedirectGuard, to target: String, from source: String = "https://example.com/favicon.ico") -> Bool {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let from = URL(string: source)!
    let task = session.dataTask(with: from)
    let response = HTTPURLResponse(url: from, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!
    final class Answer: @unchecked Sendable { var request: URLRequest? }
    let answer = Answer()
    guardian.urlSession(session, task: task, willPerformHTTPRedirection: response,
                        newRequest: URLRequest(url: URL(string: target)!)) { answer.request = $0 }
    return answer.request != nil
}

/// Serves `bodies` by path with no length header, so a reader must count.
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var bodies: [String: Data] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let body = Self.bodies[url.path],
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "image/png"])
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var offset = 0
        while offset < body.count {
            let end = min(offset + 16 * 1024, body.count)
            client?.urlProtocol(self, didLoad: body[offset..<end])
            offset = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
