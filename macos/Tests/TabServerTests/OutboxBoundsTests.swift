import Foundation
import TabProtocol
import XCTest
@testable import TabServer

/// A client that pipelines requests and never reads can't grow the server's memory:
/// its connection closes once its replies pass a limit.
final class OutboxBoundsTests: XCTestCase {
    func testRepliesPastTheMessageLimitCloseTheOutbox() {
        let outbox = Outbox(maxControlMessages: 4, maxControlBytes: 1 << 20)
        let overflowed = expectation(description: "overflow")
        outbox.onOverflow { overflowed.fulfill() }
        for id in 1...4 { outbox.push(.reply(RequestId(UInt32(id)), .pong)) }
        XCTAssertFalse(outbox.isClosed)
        XCTAssertEqual(outbox.pendingControl.messages, 4)
        outbox.push(.reply(RequestId(5), .pong))
        wait(for: [overflowed], timeout: 1)
        XCTAssertTrue(outbox.isClosed)
        XCTAssertEqual(outbox.pendingControl.messages, 0, "what was queued is freed")
        XCTAssertNil(outbox.next())
    }

    func testReplyBytesCountAgainstTheLimit() {
        let outbox = Outbox(maxControlMessages: 1000, maxControlBytes: 4096)
        let overflowed = expectation(description: "overflow")
        outbox.onOverflow { overflowed.fulfill() }
        let big = ReplyBody.error(ErrorReply(code: .badRequest, message: String(repeating: "x", count: 3000)))
        outbox.push(.reply(RequestId(1), big))
        XCTAssertFalse(outbox.isClosed)
        XCTAssertGreaterThan(outbox.pendingControl.bytes, 3000)
        outbox.push(.reply(RequestId(2), big))
        wait(for: [overflowed], timeout: 1)
        XCTAssertTrue(outbox.isClosed)
    }

    func testAReaderThatKeepsUpNeverOverflows() throws {
        let outbox = Outbox(maxControlMessages: 2, maxControlBytes: 1 << 20)
        outbox.onOverflow { XCTFail("a client that reads never overflows") }
        for id in 1...100 {
            outbox.push(.reply(RequestId(UInt32(id)), .pong))
            var reader = FrameReader()
            let frame = try XCTUnwrap(reader.frames(from: try XCTUnwrap(outbox.next())).first).decoded()
            guard case .message(.reply(let replied, .pong)) = frame else { return XCTFail("expected a pong") }
            XCTAssertEqual(replied, RequestId(UInt32(id)))
        }
        XCTAssertEqual(outbox.pendingControl.bytes, 0)
        XCTAssertFalse(outbox.isClosed)
    }

    func testCoalescedEventsDontCountTwice() {
        let outbox = Outbox(maxControlMessages: 2, maxControlBytes: 1 << 20)
        outbox.onOverflow { XCTFail("coalesced events are one message") }
        for revision in 1...50 { outbox.push(.event(.changed(topic: .catalog, revision: UInt64(revision)))) }
        XCTAssertEqual(outbox.pendingControl.messages, 1)
    }

    func testAClientThatStopsReadingIsDisconnected() throws {
        let server = try CoreTestServer()
        let (serverSide, clientSide) = try FileDescriptorStream.socketPair()
        defer { clientSide.close() }
        server.server.serve(serverSide, origin: .local)
        // Says hello, then never reads, as a client that pipelines requests and stops reading.
        try clientSide.write(try FrameEncoder.encode(.request(RequestId(1), .hello(Hello(client: .cli)))))
        let deadline = Date().addingTimeInterval(10)
        var connection: ClientConnection?
        while connection == nil, Date() < deadline {
            connection = server.server.liveConnections().first { $0.isHandshaken }
            if connection == nil { Thread.sleep(forTimeInterval: 0.01) }
        }
        let stalled = try XCTUnwrap(connection)
        let big = ReplyBody.error(ErrorReply(code: .badRequest, message: String(repeating: "x", count: 64 * 1024)))
        var pushed = 0
        while !stalled.outbox.isClosed, Date() < deadline {
            stalled.outbox.push(.reply(RequestId(UInt32(2 + pushed)), big))
            pushed += 1
        }
        XCTAssertTrue(stalled.outbox.isClosed, "the replies it didn't read closed it")
        XCTAssertLessThanOrEqual(pushed * 64 * 1024, Outbox.defaultMaxControlBytes + 2 * 1024 * 1024,
                                 "memory stays bounded")
        while server.server.liveConnections().contains(where: { $0 === stalled }), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertFalse(server.server.liveConnections().contains { $0 === stalled }, "the server let it go")
        XCTAssertEqual(try server.connect().request(.ping), .pong, "other clients are served")
    }
}
