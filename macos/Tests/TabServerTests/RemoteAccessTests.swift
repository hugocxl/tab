import CryptoKit
import Darwin
import Network
import TabProtocol
import XCTest
@testable import TabServer

final class RemoteAccessTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tab-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var file: URL { folder.appendingPathComponent("remote.json") }
    private let server = ServerInfo(build: BuildInfo(version: "test"), instance: 1, server: ServerId())

    private func makeRemote(events: ServiceEvents? = nil,
                            idleSleep: RecordingIdleSleep = RecordingIdleSleep()) -> RemoteAccess {
        RemoteAccess(file: file, server: server, events: events, bindAddress: "127.0.0.1", idleSleep: idleSleep)
    }

    /// Enabled and listening on a free loopback port.
    private func listening(_ acceptor: RecordingAcceptor,
                           idleSleep: RecordingIdleSleep = RecordingIdleSleep()) throws -> (RemoteAccess, UInt16) {
        let remote = makeRemote(idleSleep: idleSleep)
        remote.start(acceptor: acceptor)
        let port = try freePort()
        try remote.write(RemoteAccessSettings(enabled: true, port: port))
        XCTAssertEqual(remote.state().status, .listening)
        XCTAssertEqual(remote.listeningPort, port)
        return (remote, port)
    }

    // MARK: - Over TLS

    func testPairingAndAuthenticationOverTLS() throws {
        let acceptor = RecordingAcceptor()
        let (remote, port) = try listening(acceptor)
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        XCTAssertEqual(offer.hosts.first, "127.0.0.1")
        XCTAssertEqual(offer.code.count, 16)

        let phone = try Phone(port: port, fingerprint: offer.fingerprint)
        try phone.hello()
        guard case .paired(let paired) = try phone.request(.pair(PairRequest(code: offer.code, name: " Phone "))) else {
            return XCTFail("expected paired")
        }
        XCTAssertEqual(paired.server, server.server)
        XCTAssertEqual(paired.credential.token.count, 32)

        // The core receives the stream positioned after admission.
        let accepted = try XCTUnwrap(acceptor.next())
        XCTAssertEqual(accepted.origin, .mobile(paired.credential.device))
        XCTAssertEqual((accepted.stream as? MobileStream)?.hello?.client, .mobile)
        try phone.send(.request(RequestId(7), .ping))
        guard case .request(let id, .ping)? = try Phone.receive(from: accepted.stream) else {
            return XCTFail("expected the ping to reach the core")
        }
        XCTAssertEqual(id, RequestId(7))

        let state = remote.state()
        XCTAssertNil(state.pairingExpiresAt)
        XCTAssertEqual(state.devices.map(\.name), ["Phone"])
        XCTAssertEqual(state.devices.first?.connected, true)

        // The code was used up.
        let again = try Phone(port: port, fingerprint: offer.fingerprint)
        try again.hello()
        guard case .error(let refused) = try again.request(.pair(PairRequest(code: offer.code, name: "Other"))) else {
            return XCTFail("expected a refusal")
        }
        XCTAssertEqual(refused.code, .unauthorized)
        XCTAssertTrue(again.isClosedByServer())

        // A later connection authenticates with the token.
        let returning = try Phone(port: port, fingerprint: offer.fingerprint)
        try returning.hello()
        XCTAssertEqual(try returning.request(.authenticate(paired.credential)), .authenticated)
        XCTAssertEqual(try XCTUnwrap(acceptor.next()).origin, .mobile(paired.credential.device))
        XCTAssertNotNil(remote.state().devices.first?.lastSeen)

        // A wrong token is refused and closed, and never reaches the core.
        let intruder = try Phone(port: port, fingerprint: offer.fingerprint)
        try intruder.hello()
        var forged = paired.credential
        forged.token = Data(repeating: 1, count: 32)
        guard case .error(let error) = try intruder.request(.authenticate(forged)) else {
            return XCTFail("expected unauthorized")
        }
        XCTAssertEqual(error.code, .unauthorized)
        XCTAssertTrue(intruder.isClosedByServer())
        XCTAssertNil(acceptor.next(timeout: 0.3))
    }

    func testRequestsBeforeAuthenticationAreRefused() throws {
        let acceptor = RecordingAcceptor()
        let (remote, port) = try listening(acceptor)
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        let phone = try Phone(port: port, fingerprint: offer.fingerprint)
        try phone.hello()
        guard case .error(let error) = try phone.request(.readRemoteAccess) else {
            return XCTFail("expected unauthorized")
        }
        XCTAssertEqual(error.code, .unauthorized)
        XCTAssertTrue(phone.isClosedByServer())
        XCTAssertNil(acceptor.next(timeout: 0.3))
    }

    func testTheHandshakeRevealsNothingBeforeAuthentication() throws {
        let acceptor = RecordingAcceptor()
        let (remote, port) = try listening(acceptor)
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        let stranger = try Phone(port: port, fingerprint: offer.fingerprint)
        let reply = try stranger.hello()
        XCTAssertEqual(reply.server, RemoteAccess.anonymousServer)
        XCTAssertNotEqual(reply.server.build.version, server.build.version)
        XCTAssertNotEqual(reply.server.server, server.server)
        XCTAssertNil(reply.server.machine)
    }

    func testStalledConnectionsCannotKeepAPhoneOut() throws {
        let acceptor = RecordingAcceptor()
        let (remote, port) = try listening(acceptor)
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        // More than the whole pool, all finishing TLS and then going quiet.
        let stalled = try (0 ..< RemoteAccess.maxUnauthenticated + 4).map { _ in
            try Phone(port: port, fingerprint: offer.fingerprint)
        }
        XCTAssertTrue(stalled[0].isClosedByServer())
        XCTAssertLessThanOrEqual(remote.waitingCount, RemoteAccess.maxUnauthenticatedPerAddress)

        let phone = try Phone(port: port, fingerprint: offer.fingerprint)
        try phone.hello()
        guard case .paired = try phone.request(.pair(PairRequest(code: offer.code, name: "Phone"))) else {
            return XCTFail("expected paired")
        }
        XCTAssertNotNil(acceptor.next())
    }

    func testWaitingConnectionsCountPerHost() {
        let port = NWEndpoint.Port(rawValue: 7419)!
        func address(_ host: String) -> String {
            RemoteAccess.address(of: .hostPort(host: NWEndpoint.Host(host), port: port))
        }
        XCTAssertEqual(address("192.168.1.20"), "192.168.1.20")
        XCTAssertEqual(address("::ffff:192.168.1.20"), "192.168.1.20")
        XCTAssertEqual(address("2001:db8::1"), address("2001:db8::2"))
        XCTAssertNotEqual(address("2001:db8::1"), address("2001:db8:0:1::1"))
        XCTAssertNotEqual(address("192.168.1.20"), address("192.168.1.21"))
    }

    func testRevokeDisconnectsTheDevice() throws {
        let acceptor = RecordingAcceptor()
        let (remote, port) = try listening(acceptor)
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        let phone = try Phone(port: port, fingerprint: offer.fingerprint)
        try phone.hello()
        guard case .paired(let paired) = try phone.request(.pair(PairRequest(code: offer.code, name: "Phone"))) else {
            return XCTFail("expected paired")
        }
        _ = try XCTUnwrap(acceptor.next())

        try remote.revoke(paired.credential.device)
        XCTAssertTrue(phone.isClosedByServer())
        XCTAssertTrue(remote.state().devices.isEmpty)
        XCTAssertThrowsError(try remote.authenticate(paired.credential))

        let returning = try Phone(port: port, fingerprint: offer.fingerprint)
        try returning.hello()
        guard case .error = try returning.request(.authenticate(paired.credential)) else {
            return XCTFail("a revoked device must not authenticate")
        }
    }

    func testTheMacStaysAwakeOnlyWhileAPairedPhoneCanReachIt() throws {
        let idleSleep = RecordingIdleSleep()
        let (remote, port) = try listening(RecordingAcceptor(), idleSleep: idleSleep)
        XCTAssertFalse(idleSleep.held, "nothing to stay awake for before a phone pairs")

        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        let paired = try remote.pair(PairRequest(code: offer.code, name: "Phone"))
        XCTAssertTrue(idleSleep.held)

        try remote.write(RemoteAccessSettings(enabled: true, port: port, allowsSleep: true))
        XCTAssertFalse(idleSleep.held)
        try remote.write(RemoteAccessSettings(enabled: true, port: port))
        XCTAssertTrue(idleSleep.held)

        try remote.write(RemoteAccessSettings(enabled: false, port: port))
        XCTAssertFalse(idleSleep.held, "access off lets the Mac sleep")
        try remote.write(RemoteAccessSettings(enabled: true, port: port))
        XCTAssertTrue(idleSleep.held)

        try remote.revoke(paired.credential.device)
        XCTAssertFalse(idleSleep.held, "no paired phone lets the Mac sleep")

        let reopened = makeRemote(idleSleep: idleSleep)
        try reopened.write(RemoteAccessSettings(enabled: true, port: port, allowsSleep: true))
        XCTAssertTrue(reopened.state().settings.allowsSleep)
        XCTAssertTrue(try RemoteStoreFile.load(file).settings.allowsSleep, "the choice is saved")
        remote.stop()
    }

    func testDisablingStopsListeningAndDisconnectsEveryone() throws {
        let acceptor = RecordingAcceptor()
        let (remote, port) = try listening(acceptor)
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        let phone = try Phone(port: port, fingerprint: offer.fingerprint)
        try phone.hello()
        guard case .paired = try phone.request(.pair(PairRequest(code: offer.code, name: "Phone"))) else {
            return XCTFail("expected paired")
        }
        _ = try XCTUnwrap(acceptor.next())
        let waiting = try Phone(port: port, fingerprint: offer.fingerprint)

        try remote.write(RemoteAccessSettings(enabled: false, port: port))
        XCTAssertTrue(phone.isClosedByServer())
        XCTAssertTrue(waiting.isClosedByServer())
        XCTAssertEqual(remote.state().status, .disabled)
        XCTAssertEqual(remote.state().devices.count, 1, "disabling keeps paired devices")
        XCTAssertThrowsError(try Phone(port: port, fingerprint: offer.fingerprint, timeout: 1))
        XCTAssertThrowsError(try remote.startPairing(hosts: []))
    }

    func testThePhonePinsTheCertificate() throws {
        let (remote, port) = try listening(RecordingAcceptor())
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        XCTAssertThrowsError(try Phone(port: port, fingerprint: Data(repeating: 0, count: 32), timeout: 2))
        XCTAssertNoThrow(try Phone(port: port, fingerprint: offer.fingerprint))
    }

    // MARK: - Guessing and flooding

    func testWrongPairingCodesInARowWithdrawTheCode() throws {
        let (remote, _) = try listening(RecordingAcceptor())
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        var wrong = offer.code
        wrong[0] ^= 0xFF
        for _ in 0 ..< RemoteAccess.maxFailedPairings {
            XCTAssertThrowsError(try remote.pair(PairRequest(code: wrong, name: "Guess")))
        }
        XCTAssertNil(remote.state().pairingExpiresAt, "the code is withdrawn")
        XCTAssertThrowsError(try remote.pair(PairRequest(code: offer.code, name: "Phone")), "even the right code is gone now")

        // A new code starts the count again, and a few mistakes don't withdraw it.
        let next = try remote.startPairing(hosts: ["127.0.0.1"])
        var miss = next.code
        miss[0] ^= 0xFF
        for _ in 0 ..< RemoteAccess.maxFailedPairings - 1 {
            XCTAssertThrowsError(try remote.pair(PairRequest(code: miss, name: "Typo")))
        }
        XCTAssertNoThrow(try remote.pair(PairRequest(code: next.code, name: "Phone")))
    }

    func testAnAddressThatKeepsFailingIsTurnedAwayForAWhile() throws {
        let remote = makeRemote()
        let clock = MobileBox<UInt64>(1_000)
        remote.clock = { clock.value }
        for _ in 0 ..< RemoteAccess.maxFailuresPerAddress - 1 { remote.recordFailure(from: "192.0.2.9") }
        XCTAssertFalse(remote.isTurnedAway("192.0.2.9"))
        remote.recordFailure(from: "192.0.2.9")
        XCTAssertTrue(remote.isTurnedAway("192.0.2.9"))
        XCTAssertFalse(remote.isTurnedAway("192.0.2.10"), "only that address")
        clock.value += RemoteAccess.failureCooldown + 1
        XCTAssertFalse(remote.isTurnedAway("192.0.2.9"), "the cooldown ends")
        remote.recordFailure(from: "192.0.2.9")
        XCTAssertFalse(remote.isTurnedAway("192.0.2.9"), "and the count starts over")

        // Many addresses can't grow the table without bound.
        for index in 0 ..< RemoteAccess.maxTrackedAddresses + 50 { remote.recordFailure(from: "10.0.\(index / 256).\(index % 256)") }
    }

    func testForgedTokensOverTLSGetTheAddressTurnedAway() throws {
        let acceptor = RecordingAcceptor()
        let (remote, port) = try listening(acceptor)
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        let forged = DeviceCredential(device: DeviceId(), token: Data(repeating: 1, count: 32))
        for _ in 0 ..< RemoteAccess.maxFailuresPerAddress {
            let intruder = try Phone(port: port, fingerprint: offer.fingerprint)
            try intruder.hello()
            guard case .error(let error) = try intruder.request(.authenticate(forged)) else { return XCTFail("expected a refusal") }
            XCTAssertEqual(error.code, .unauthorized)
            XCTAssertTrue(intruder.isClosedByServer())
        }
        XCTAssertTrue(remote.isTurnedAway("127.0.0.1"))
        XCTAssertThrowsError(try Phone(port: port, fingerprint: offer.fingerprint, timeout: 1).hello(),
                             "the next connection from it is closed at once")
        XCTAssertNil(acceptor.next(timeout: 0.2))
    }

    func testFramesOtherThanControlJSONAreRefusedBeforeAuthentication() throws {
        let acceptor = RecordingAcceptor()
        let (remote, port) = try listening(acceptor)
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        let stranger = try Phone(port: port, fingerprint: offer.fingerprint)
        // A screen frame on channel 0: never handed to the screen decoder.
        var frame = Data([0, 0, 0, 4, FrameKind.screen.rawValue, 0, 0, 0, 0])
        frame.append(contentsOf: [1, 2, 3, 4])
        try stranger.stream.write(frame)
        XCTAssertTrue(stranger.isClosedByServer())
        // JSON on another channel is refused the same way.
        let other = try Phone(port: port, fingerprint: offer.fingerprint)
        var json = try FrameEncoder.encode(.request(RequestId(1), .hello(Hello(client: .mobile))))
        json[8] = 1
        try other.stream.write(json)
        XCTAssertTrue(other.isClosedByServer())
        XCTAssertNil(acceptor.next(timeout: 0.2))
    }

    func testADeviceKeepsAtMostItsConnectionLimit() throws {
        let acceptor = RecordingAcceptor()
        let (remote, port) = try listening(acceptor)
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        let paired = try remote.pair(PairRequest(code: offer.code, name: "Phone"))
        var phones: [Phone] = []
        for _ in 0 ..< RemoteAccess.maxConnectionsPerDevice + 1 {
            let phone = try Phone(port: port, fingerprint: offer.fingerprint)
            try phone.hello()
            XCTAssertEqual(try phone.request(.authenticate(paired.credential)), .authenticated)
            _ = try XCTUnwrap(acceptor.next())
            phones.append(phone)
        }
        XCTAssertTrue(phones[0].isClosedByServer(), "the oldest connection makes way")
        XCTAssertEqual(remote.connectionCount(of: paired.credential.device), RemoteAccess.maxConnectionsPerDevice)
    }

    // MARK: - Identity

    func testResettingTheIdentityReplacesTheCertificateAndForgetsEveryPhone() throws {
        let acceptor = RecordingAcceptor()
        let (remote, port) = try listening(acceptor)
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        let phone = try Phone(port: port, fingerprint: offer.fingerprint)
        try phone.hello()
        guard case .paired(let paired) = try phone.request(.pair(PairRequest(code: offer.code, name: "Phone"))) else {
            return XCTFail("expected paired")
        }
        _ = try XCTUnwrap(acceptor.next())
        let before = try XCTUnwrap(RemoteStoreFile.load(file).identity)

        try remote.resetIdentity()
        XCTAssertTrue(phone.isClosedByServer(), "connected phones are disconnected")
        XCTAssertTrue(remote.state().devices.isEmpty, "every phone pairs again")
        XCTAssertEqual(remote.state().status, .listening)
        let after = try XCTUnwrap(RemoteStoreFile.load(file).identity)
        XCTAssertNotEqual(after.certificate, before.certificate)
        XCTAssertNotEqual(after.privateKey, before.privateKey)
        XCTAssertThrowsError(try remote.authenticate(paired.credential))
        XCTAssertThrowsError(try Phone(port: port, fingerprint: offer.fingerprint, timeout: 2), "the old pin no longer matches")

        let next = try remote.startPairing(hosts: ["127.0.0.1"])
        XCTAssertNotEqual(next.fingerprint, offer.fingerprint)
        XCTAssertNoThrow(try Phone(port: port, fingerprint: next.fingerprint))
    }

    func testRemoteJSONIsKeptOutOfBackups() throws {
        let (_, _) = try listening(RecordingAcceptor())
        XCTAssertTrue(RemoteStoreFile.isExcludedFromBackup(file), "it holds the server's private key")
    }

    // MARK: - Pairing codes

    func testPairingCodesExpireAndCanBeCancelled() throws {
        let (remote, _) = try listening(RecordingAcceptor())
        let now = MobileBox<UInt64>(1_000_000)
        remote.clock = { now.value }

        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        XCTAssertEqual(offer.expiresAt, 1_000_000 + 300)
        XCTAssertEqual(remote.state().pairingExpiresAt, offer.expiresAt)
        for _ in 0 ..< 5 {
            XCTAssertThrowsError(try remote.pair(PairRequest(code: Data(repeating: 0, count: 16), name: "Phone")))
        }
        now.value += 301
        XCTAssertNil(remote.state().pairingExpiresAt)
        XCTAssertThrowsError(try remote.pair(PairRequest(code: offer.code, name: "Phone")))

        let second = try remote.startPairing(hosts: ["127.0.0.1"])
        XCTAssertNotEqual(second.code, offer.code)
        let third = try remote.startPairing(hosts: ["127.0.0.1"])
        XCTAssertThrowsError(try remote.pair(PairRequest(code: second.code, name: "Phone")),
                             "only the latest code is valid")
        remote.cancelPairing()
        XCTAssertThrowsError(try remote.pair(PairRequest(code: third.code, name: "Phone")))

        let fourth = try remote.startPairing(hosts: ["127.0.0.1"])
        let paired = try remote.pair(PairRequest(code: fourth.code, name: "Phone"))
        XCTAssertEqual(try remote.authenticate(paired.credential), paired.credential.device)
    }

    /// A client that leaves cancels its own code, never one asked for later.
    func testAClosedClientCancelsOnlyItsOwnCode() throws {
        let (remote, _) = try listening(RecordingAcceptor())
        let first = try remote.startPairing(hosts: ["127.0.0.1"])
        let second = try remote.startPairing(hosts: ["127.0.0.1"])
        remote.cancelPairing(code: first.code)
        XCTAssertNotNil(remote.state().pairingExpiresAt)
        remote.cancelPairing(code: second.code)
        XCTAssertNil(remote.state().pairingExpiresAt)
        XCTAssertThrowsError(try remote.pair(PairRequest(code: second.code, name: "Phone")))
    }

    func testPairingNeedsAccessOnAndListening() throws {
        let remote = makeRemote()
        XCTAssertThrowsError(try remote.startPairing(hosts: []))
        // Enabled but no acceptor yet: not listening.
        try remote.write(RemoteAccessSettings(enabled: true, port: try freePort()))
        XCTAssertNotEqual(remote.state().status, .listening)
        XCTAssertThrowsError(try remote.startPairing(hosts: []))
        XCTAssertThrowsError(try remote.write(RemoteAccessSettings(enabled: true, port: 80)))
        XCTAssertThrowsError(try remote.startPairing(hosts: ["bad host:22"]))
    }

    // MARK: - remote.json

    func testSavedAccessRoundTripsWithPrivatePermissions() throws {
        let events = RecordingEvents()
        let (remote, port) = try listening(RecordingAcceptor())
        let offer = try remote.startPairing(hosts: ["127.0.0.1"])
        let paired = try remote.pair(PairRequest(code: offer.code, name: "Phone"))
        remote.stop()

        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains(paired.credential.token.hexString), "the token itself is never stored")

        let reopened = makeRemote(events: events)
        let state = reopened.state()
        XCTAssertEqual(state.settings, RemoteAccessSettings(enabled: true, port: port))
        XCTAssertEqual(state.devices.map(\.id), [paired.credential.device])
        XCTAssertEqual(try reopened.authenticate(paired.credential), paired.credential.device)
        XCTAssertFalse(events.received.isEmpty)
        reopened.start(acceptor: RecordingAcceptor())
        let again = try reopened.startPairing(hosts: ["127.0.0.1"])
        XCTAssertEqual(again.fingerprint, offer.fingerprint, "the certificate survives restarts")
        reopened.stop()
    }

    func testUnknownKeysAreIgnoredAndMissingOnesDefault() throws {
        try Data(#"{"enabled": false, "future": [1, 2]}"#.utf8).write(to: file)
        let remote = makeRemote()
        XCTAssertEqual(remote.state().settings, RemoteAccessSettings(enabled: false, port: 7419))
        XCTAssertEqual(remote.state().status, .disabled)
    }

    func testAnUnreadableFileIsKeptWhileAccessStaysOff() throws {
        try Data("damaged".utf8).write(to: file)
        let remote = makeRemote()
        guard case .failed = remote.state().status else { return XCTFail("expected failed") }
        try remote.write(RemoteAccessSettings(enabled: false, port: 7419))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "damaged")
        try remote.write(RemoteAccessSettings(enabled: true, port: 7419))
        XCTAssertNotNil(try RemoteStoreFile.load(file).identity)
    }

    // MARK: - Hosts and certificate

    func testPairingHostsListGivenAddressesFirstOnce() {
        let hosts = PairingHosts.candidates(given: ["Example.com", "10.0.0.2"],
                                            interfaces: ["100.101.1.2", "10.0.0.2", "192.168.1.4"],
                                            localName: "example.com")
        XCTAssertEqual(hosts, ["Example.com", "10.0.0.2", "192.168.1.4", "100.101.1.2"])
        let many = PairingHosts.candidates(given: (1 ... 12).map { "10.0.0.\($0)" }, interfaces: [], localName: nil)
        XCTAssertEqual(many.count, 8)
        XCTAssertEqual(PairingHosts.localName("mac"), "mac.local")
        XCTAssertNil(PairingHosts.localName("my mac"))
        XCTAssertEqual(PairingHosts.displayName("studio.local"), "studio")
    }

    func testGeneratedCertificateParsesWithItsKey() throws {
        let identity = try ServerCertificate.generate()
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, identity.certificate as CFData))
        let publicKey = try XCTUnwrap(SecCertificateCopyKey(certificate))
        let expected = try P256.Signing.PrivateKey(x963Representation: identity.privateKey).publicKey
        XCTAssertEqual(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?, expected.x963Representation)
        XCTAssertEqual(SecCertificateCopySubjectSummary(certificate) as String?, "Tab")
        _ = try ServerCertificate.secIdentity(identity)
    }
}

// MARK: - Support

private final class RecordingAcceptor: ConnectionAcceptor, @unchecked Sendable {
    struct Accepted {
        var stream: ByteStream
        var origin: ConnectionOrigin
    }

    private let lock = NSLock()
    private var accepted: [Accepted] = []
    private let available = DispatchSemaphore(value: 0)

    func accept(stream: ByteStream, origin: ConnectionOrigin) {
        lock.lock()
        accepted.append(Accepted(stream: stream, origin: origin))
        lock.unlock()
        available.signal()
    }

    func next(timeout: TimeInterval = 5) -> Accepted? {
        guard available.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return accepted.removeFirst()
    }
}

final class RecordingIdleSleep: IdleSleepPreventing, @unchecked Sendable {
    private let lock = NSLock()
    private var current = false

    var held: Bool { lock.withLock { current } }

    func hold(_ held: Bool) {
        lock.withLock { current = held }
    }
}

private final class RecordingEvents: ServiceEvents, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [EventBody] = []

    var received: [EventBody] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func broadcast(_ event: EventBody) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func send(_ event: EventBody, to client: ClientId) {}
}

/// A phone: a TLS client that pins the server's certificate fingerprint.
private final class Phone {
    let stream: MobileStream
    private var nextId: UInt32 = 1

    init(port: UInt16, fingerprint: Data, timeout: TimeInterval = 5) throws {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            let leaf = chain?.first.map { SecCertificateCopyData($0) as Data }
            complete(leaf.map { Data(SHA256.hash(data: $0)) } == fingerprint)
        }, DispatchQueue(label: "phone.verify"))
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                      using: NWParameters(tls: tls))
        stream = MobileStream(connection: connection, queue: DispatchQueue(label: "phone"))
        guard stream.start(timeout: timeout) else { throw TransportError.closed }
    }

    @discardableResult
    func hello() throws -> HelloReply {
        guard case .hello(let reply) = try request(.hello(Hello(client: .mobile, clientId: ClientId()))) else {
            throw TransportError.closed
        }
        XCTAssertEqual(reply.version, .current)
        return reply
    }

    func send(_ message: Message) throws {
        try stream.write(try FrameEncoder.encode(message))
    }

    func request(_ body: RequestBody) throws -> ReplyBody {
        let id = RequestId(nextId)
        nextId += 1
        try send(.request(id, body))
        guard case .reply(let replyId, let reply)? = try Phone.receive(from: stream), replyId == id else {
            throw TransportError.closed
        }
        return reply
    }

    /// The server ended the connection within a few seconds.
    func isClosedByServer() -> Bool {
        let deadline = Date().addingTimeInterval(5)
        var byte = [UInt8](repeating: 0, count: 1)
        while Date() < deadline {
            do {
                if try byte.withUnsafeMutableBytes({ try stream.read(into: $0) }) == 0 { return true }
            } catch {
                return true
            }
        }
        return false
    }

    static func receive(from stream: ByteStream) throws -> Message? {
        var reader = FrameReader()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let frame = try reader.next() {
                guard case .message(let message) = try frame.decoded() else { return nil }
                return message
            }
            let count = try chunk.withUnsafeMutableBytes { try stream.read(into: $0) }
            if count == 0 { return nil }
            reader.append(Data(chunk[0 ..< count]))
        }
    }
}

/// A loopback port nothing listens on right now.
private func freePort() throws -> UInt16 {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw TransportError.closed }
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic -> Int32 in
            guard bind(descriptor, generic, length) == 0 else { return -1 }
            return getsockname(descriptor, generic, &length)
        }
    }
    guard bound == 0 else { throw TransportError.closed }
    return UInt16(bigEndian: address.sin_port)
}
