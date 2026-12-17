import CryptoKit
import TabProtocol
import XCTest
@testable import TabServer

final class MobilePushTests: XCTestCase {
    private final class Recorder: PushTransport, @unchecked Sendable {
        let lock = NSLock()
        var sent: [(PushMessage, PushRegistration)] = []
        var outcome: PushOutcome = .delivered
        let delivered = XCTestExpectation(description: "push sent")

        func send(_ message: PushMessage, to registration: PushRegistration) async -> PushOutcome {
            lock.withLock { sent.append((message, registration)) }
            delivered.fulfill()
            return outcome
        }
    }

    private let phone = PushRegistration(token: Data(repeating: 4, count: 32), topic: "com.hugocxl.tab", sandbox: true)

    private func event(_ id: UInt64, read: Bool = false, kind: EventKind = .attention) -> AgentEvent {
        AgentEvent(id: id, session: SessionId(), repository: RepositoryId(), provider: .claude, timestamp: 0, kind: kind, read: read)
    }

    private func push(_ recorder: Recorder, unread: @escaping @Sendable (UInt64) -> Bool,
                      dropped: (@Sendable (Data) -> Void)? = nil) -> MobilePush {
        let phone = phone
        return MobilePush(delay: 0.05, transport: { recorder }, hooks: MobilePush.Hooks(
            registrations: { [phone] }, drop: dropped ?? { _ in }, unread: unread,
            describe: { PushMessage(title: "Fix the build", subtitle: "tab", body: "Claude Code: Needs your attention",
                                    server: ServerId(), session: $0.session, event: $0.id) }))
    }

    func testPushesOnlyNewEventsStillUnreadAfterTheDelay() {
        let recorder = Recorder()
        let readInTime: UInt64 = 12
        let push = push(recorder, unread: { $0 != readInTime })
        // Events from before the server started are never pushed.
        push.activityChanged([event(10)])
        push.activityChanged([event(11), event(readInTime), event(13, read: true), event(10)])
        wait(for: [recorder.delivered], timeout: 2)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(recorder.lock.withLock { recorder.sent.map(\.0.event) }, [11])
        XCTAssertEqual(recorder.lock.withLock { recorder.sent.first?.1 }, phone)
    }

    func testATokenAPNsRefusesIsDropped() {
        let recorder = Recorder()
        recorder.outcome = .invalidToken
        let dropped = XCTestExpectation(description: "token dropped")
        let push = push(recorder, unread: { _ in true }, dropped: { [phone] token in
            XCTAssertEqual(token, phone.token)
            dropped.fulfill()
        })
        push.activityChanged([])
        push.activityChanged([event(1)])
        wait(for: [recorder.delivered, dropped], timeout: 2)
    }

    func testApprovalPushesNameTheRequestTheyAskAbout() throws {
        let session = SessionId()
        let approval = PushMessage(title: "Fix the build", body: "Claude Code: Needs your attention", server: ServerId(),
                                   session: session, event: 7, category: "agent.approval", request: "approval-42")
        let payload = approval.payload()
        XCTAssertEqual(payload["request"] as? String, "approval-42")
        XCTAssertEqual(payload["event"] as? String, "7")
        XCTAssertEqual((payload["aps"] as? [String: Any])?["category"] as? String, "agent.approval")
        // It survives the JSON the transports send.
        let json = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: payload)) as? [String: Any]
        XCTAssertEqual(json?["request"] as? String, "approval-42")

        let finished = PushMessage(title: "Done", body: "Claude Code: Finished", server: ServerId(), session: session,
                                   event: 8, category: "agent.finished")
        XCTAssertNil(finished.payload()["request"], "only an approval names a request")
    }

    func testThePendingApprovalIsTheFirstUnansweredOneThatIsntAQuestion() {
        var snapshot = AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude)
        XCTAssertNil(Server.pendingApproval(in: snapshot))
        snapshot.items = [
            AgentChatItem(id: "answered", kind: .approval, text: "Bash", isComplete: true),
            AgentChatItem(id: "tool", kind: .tool, text: "Read", isComplete: false),
            AgentChatItem(id: "waiting", kind: .approval, text: "Bash", isComplete: false),
            AgentChatItem(id: "later", kind: .approval, text: "Write", isComplete: false),
        ]
        XCTAssertEqual(Server.pendingApproval(in: snapshot), "waiting")
    }

    func testPushRegistrationSurvivesSavingAndLoading() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tab-push-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("remote.json")
        var store = RemoteStore()
        store.devices = [StoredDevice(id: DeviceId(), name: "iPhone", salt: Data(count: 16), tokenHash: Data(count: 32),
                                      pairedAt: 1, push: phone),
                         StoredDevice(id: DeviceId(), name: "iPad", salt: Data(count: 16), tokenHash: Data(count: 32), pairedAt: 2)]
        try RemoteStoreFile.save(store, to: file)
        let loaded = try RemoteStoreFile.load(file)
        XCTAssertEqual(loaded.devices.map(\.push), [phone, nil])
    }

    func testProviderTokenIsASignedES256TokenReusedWhileFresh() throws {
        let key = P256.Signing.PrivateKey()
        let transport = APNsPushTransport(keyId: "KEY123", teamId: "TEAM456", key: key)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let token = transport.providerToken(now: now)
        XCTAssertEqual(transport.providerToken(now: now.addingTimeInterval(60)), token)
        XCTAssertNotEqual(transport.providerToken(now: now.addingTimeInterval(APNsPushTransport.tokenLifetime + 1)), token)
        let parts = token.split(separator: ".").map(String.init)
        XCTAssertEqual(parts.count, 3)
        func decode(_ part: String) throws -> Data {
            var base64 = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
            return try XCTUnwrap(Data(base64Encoded: base64))
        }
        XCTAssertEqual(String(decoding: try decode(parts[0]), as: UTF8.self), #"{"alg":"ES256","kid":"KEY123"}"#)
        XCTAssertEqual(String(decoding: try decode(parts[1]), as: UTF8.self), #"{"iss":"TEAM456","iat":1800000000}"#)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: try decode(parts[2]))
        XCTAssertTrue(key.publicKey.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)))
    }
}
