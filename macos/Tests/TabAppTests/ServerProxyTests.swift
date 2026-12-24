import TabProtocol
import XCTest
@testable import TabApp

/// The SOCKS5 handshake of a remote tab's browser proxy, and the reserved
/// names that keep `localhost` going through it.
final class ServerProxyTests: XCTestCase {
    func testTheHandshakeNeedsThePasswordMethodAndTheProxysCredentials() {
        XCTAssertEqual(SOCKS5.greeting(Data([5])), .needMore)
        XCTAssertEqual(SOCKS5.greeting(Data([5, 2, 0, 2])), .done(true, consumed: 4))
        XCTAssertEqual(SOCKS5.greeting(Data([5, 1, 0])), .done(false, consumed: 3), "no password offered")
        XCTAssertEqual(SOCKS5.greeting(Data([4, 1, 0])), .invalid(reply: nil), "SOCKS4 is refused")

        func auth(_ user: String, _ pass: String) -> Data {
            Data([1, UInt8(user.utf8.count)] + Array(user.utf8) + [UInt8(pass.utf8.count)] + Array(pass.utf8))
        }
        XCTAssertEqual(SOCKS5.credentials(auth("u", "secret"), username: "u", password: "secret"), .done(true, consumed: 10))
        XCTAssertEqual(SOCKS5.credentials(auth("u", "guess!"), username: "u", password: "secret"), .done(false, consumed: 10))
        XCTAssertEqual(SOCKS5.credentials(auth("other", "secret"), username: "u", password: "secret"),
                       .done(false, consumed: 14))
        XCTAssertEqual(SOCKS5.credentials(auth("u", "secret").prefix(5), username: "u", password: "secret"), .needMore)
        XCTAssertEqual(SOCKS5.credentials(Data([2, 0, 0]), username: "u", password: "p"), .invalid(reply: Data([1, 1])))
    }

    func testConnectRequestsKeepNamesForTheServerToResolve() {
        let name = Data([5, 1, 0, 3, 9] + Array("localhost".utf8) + [0x0B, 0xB8])
        XCTAssertEqual(SOCKS5.request(name), .done(SOCKS5.Target(host: "localhost", port: 3000), consumed: 16))
        XCTAssertEqual(SOCKS5.request(name.prefix(10)), .needMore)
        let ipv4 = Data([5, 1, 0, 1, 127, 0, 0, 1, 0x1F, 0x91])
        XCTAssertEqual(SOCKS5.request(ipv4), .done(SOCKS5.Target(host: "127.0.0.1", port: 8081), consumed: 10))
        let ipv6 = Data([5, 1, 0, 4] + [UInt8](repeating: 0, count: 15) + [1, 0, 80])
        XCTAssertEqual(SOCKS5.request(ipv6), .done(SOCKS5.Target(host: "::1", port: 80), consumed: 22))
        XCTAssertEqual(SOCKS5.request(Data([5, 2, 0, 1, 1, 2, 3, 4, 0, 80])), .invalid(reply: SOCKS5.reply(.commandNotSupported)),
                       "only CONNECT")
        XCTAssertEqual(SOCKS5.request(Data([5, 1, 0, 9, 0])), .invalid(reply: SOCKS5.reply(.addressNotSupported)))
        XCTAssertEqual(SOCKS5.request(Data([5, 1, 0, 3, 3] + Array("a\nb".utf8) + [0, 80])),
                       .invalid(reply: SOCKS5.reply(.addressNotSupported)), "control characters aren't names")
        XCTAssertEqual(SOCKS5.request(Data([5, 1, 0, 1, 1, 2, 3, 4, 0, 0])), .invalid(reply: SOCKS5.reply(.notAllowed)))
    }

    func testLoopbackLoadsUnderReservedNamesAndShowsTheRealOnes() {
        XCTAssertEqual(RemoteLoopback.proxied("http://localhost:3000/a?b=1"), "http://localhost.tab-remote:3000/a?b=1")
        XCTAssertEqual(RemoteLoopback.proxied("http://127.0.0.1:8081/"), "http://127.0.0.1.tab-remote:8081/")
        XCTAssertEqual(RemoteLoopback.proxied("http://[::1]:5173/"), "http://ip6-localhost.tab-remote:5173/")
        XCTAssertEqual(RemoteLoopback.proxied("https://example.com/"), "https://example.com/")
        for url in ["http://localhost:3000/a?b=1", "http://127.0.0.1:8081/", "http://[::1]:5173/"] {
            XCTAssertEqual(RemoteLoopback.unproxied(RemoteLoopback.proxied(url)), url)
        }
        XCTAssertEqual(RemoteLoopback.unproxied("http://evil.tab-remote/"), "http://evil.tab-remote/")
        XCTAssertEqual(RemoteLoopback.serverHost("LOCALHOST.tab-remote"), "localhost")
        XCTAssertEqual(RemoteLoopback.serverHost("ip6-localhost.tab-remote"), "::1")
        XCTAssertEqual(RemoteLoopback.serverHost("example.com"), "example.com")
    }

    func testEachProfileGetsItsOwnStableStoreOnEachServer() {
        let server = ServerId()
        let first = BrowserProfiles.remoteIdentifier(profile: "", server: server)
        XCTAssertEqual(first, BrowserProfiles.remoteIdentifier(profile: "", server: server))
        XCTAssertNotEqual(first, BrowserProfiles.remoteIdentifier(profile: "work", server: server))
        XCTAssertNotEqual(first, BrowserProfiles.remoteIdentifier(profile: "", server: ServerId()))
    }

    func testLoopbackHTTPProxyRewritesReservedHostOriginAndReferer() {
        XCTAssertEqual(LoopbackHTTPProxy.unproxiedHostHeader("localhost.tab-remote:4321"), "localhost:4321")
        XCTAssertEqual(LoopbackHTTPProxy.unproxiedHostHeader("LOCALHOST.TAB-REMOTE."), "localhost")
        XCTAssertEqual(LoopbackHTTPProxy.unproxiedHostHeader("127.0.0.1.tab-remote:8080"), "127.0.0.1:8080")
        XCTAssertEqual(LoopbackHTTPProxy.unproxiedHostHeader("ip6-localhost.tab-remote:5173"), "[::1]:5173")
        XCTAssertEqual(LoopbackHTTPProxy.unproxiedHostHeader("ip6-localhost.tab-remote"), "[::1]")
        XCTAssertEqual(LoopbackHTTPProxy.unproxiedHostHeader("example.com:443"), "example.com:443")

        var rewriter = LoopbackHTTPProxy.RequestRewriter()
        let raw = "GET / HTTP/1.1\r\n" +
            "Host: localhost.tab-remote:4321\r\n" +
            "Origin: http://localhost.tab-remote:4321\r\n" +
            "Referer: http://localhost.tab-remote:4321/docs?x=1\r\n" +
            "User-Agent: Tab\r\n\r\n"
        var heads: [Bool] = []
        // Split across arbitrary TCP boundaries to verify incremental buffering.
        var output = Data()
        let bytes = Array(raw.utf8)
        for index in stride(from: 0, to: bytes.count, by: 7) {
            let chunk = Data(bytes[index ..< min(index + 7, bytes.count)])
            output.append(rewriter.feed(chunk) { heads.append($0) })
        }
        let rewritten = String(decoding: output, as: UTF8.self)
        XCTAssertTrue(rewritten.contains("Host: localhost:4321\r\n"), rewritten)
        XCTAssertTrue(rewritten.contains("Origin: http://localhost:4321\r\n"), rewritten)
        XCTAssertTrue(rewritten.contains("Referer: http://localhost:4321/docs?x=1\r\n"), rewritten)
        XCTAssertFalse(rewritten.contains("tab-remote"), rewritten)
        XCTAssertEqual(heads, [false])
    }

    func testLoopbackHTTPProxyHandlesKeepAliveBodiesChunkedAndWebSocketUpgrade() {
        var rewriter = LoopbackHTTPProxy.RequestRewriter()
        var heads: [Bool] = []

        // 1. POST with Content-Length
        let post = "POST /api HTTP/1.1\r\nHost: localhost.tab-remote:3000\r\nContent-Length: 5\r\n\r\nhello"
        // 2. Chunked POST
        let chunked = "POST /stream HTTP/1.1\r\nHost: 127.0.0.1.tab-remote:3000\r\nTransfer-Encoding: chunked\r\n\r\n" +
            "4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n"
        // 3. HEAD request
        let head = "HEAD /check HTTP/1.1\r\nHost: ip6-localhost.tab-remote:3000\r\n\r\n"
        // 4. WebSocket upgrade followed by raw frames
        let upgrade = "GET /ws HTTP/1.1\r\nHost: localhost.tab-remote:3000\r\nOrigin: http://localhost.tab-remote:3000\r\n" +
            "Upgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        let wsFrame = Data([0x81, 0x02, 0x68, 0x69])

        var out = Data()
        out.append(rewriter.feed(Data((post + chunked + head + upgrade).utf8)) { heads.append($0) })
        out.append(rewriter.feed(wsFrame) { heads.append($0) })

        XCTAssertEqual(heads, [false, false, true, false])
        let prefix = String(decoding: out.dropLast(wsFrame.count), as: UTF8.self)
        XCTAssertTrue(prefix.contains("Host: localhost:3000\r\nContent-Length: 5\r\n\r\nhello"))
        XCTAssertTrue(prefix.contains("Host: 127.0.0.1:3000\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n"))
        XCTAssertTrue(prefix.contains("Host: [::1]:3000\r\n\r\n"))
        XCTAssertTrue(prefix.contains("Host: localhost:3000\r\nOrigin: http://localhost:3000\r\nUpgrade: websocket"))
        XCTAssertEqual(out.suffix(wsFrame.count), wsFrame, "raw WebSocket frames pass through untouched")
    }

    func testLoopbackHTTPProxyRewritesResponseRedirectsCORSAndStreamsChunks() {
        var rewriter = LoopbackHTTPProxy.ResponseRewriter()
        var pendingHeads = [false, true, false, false]
        let popHead = { pendingHeads.removeFirst() }

        // 1. 302 redirect + CORS header with empty body
        let redirect = "HTTP/1.1 302 Found\r\nLocation: http://localhost:4321/login\r\n" +
            "Access-Control-Allow-Origin: http://localhost:4321\r\nContent-Length: 0\r\n\r\n"
        // 2. HEAD response with non-zero Content-Length (must NOT wait for body!)
        let headReply = "HTTP/1.1 200 OK\r\nContent-Length: 9999\r\n\r\n"
        // 3. 100 Continue interim + chunked 200 OK
        let interim = "HTTP/1.1 100 Continue\r\n\r\n"
        let chunkedStart = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n"
        let chunkedEnd = "0\r\n\r\n"
        // 4. 101 Switching Protocols + raw WebSocket payload
        let switched = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n"
        let rawWS = Data([0x81, 0x03, 0x62, 0x79, 0x65])

        let first = String(decoding: rewriter.feed(Data((redirect + headReply + interim + chunkedStart).utf8), popIsHead: popHead), as: UTF8.self)
        XCTAssertTrue(first.contains("Location: http://localhost.tab-remote:4321/login\r\n"), first)
        XCTAssertTrue(first.contains("Access-Control-Allow-Origin: http://localhost.tab-remote:4321\r\n"), first)
        XCTAssertTrue(first.contains("5\r\nhello\r\n"), "chunked data streams immediately without waiting for final chunk")

        var rest = rewriter.feed(Data((chunkedEnd + switched).utf8), popIsHead: popHead)
        rest.append(rewriter.feed(rawWS, popIsHead: popHead))
        XCTAssertEqual(rest.suffix(rawWS.count), rawWS)
        XCTAssertTrue(pendingHeads.isEmpty)
    }

    func testLoopbackHTTPProxyPassesTLSThroughImmediately() {
        let clientHello = Data([0x16, 0x03, 0x01, 0x00, 0x05, 0x01, 0x00, 0x00, 0x01, 0x00])
        var requestRewriter = LoopbackHTTPProxy.RequestRewriter()
        XCTAssertEqual(requestRewriter.feed(clientHello), clientHello)

        let serverHello = Data([0x16, 0x03, 0x03, 0x00, 0x04, 0x02, 0x00, 0x00, 0x00])
        var responseRewriter = LoopbackHTTPProxy.ResponseRewriter()
        XCTAssertEqual(responseRewriter.feed(serverHello), serverHello)
    }
}
