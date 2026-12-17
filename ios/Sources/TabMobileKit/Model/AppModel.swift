import Foundation
import Observation
import TabProtocol

/// Every paired Mac, and pairing new ones.
@MainActor
@Observable
public final class AppModel {
    public private(set) var servers: [ServerModel] = []
    /// A tapped notification's pane, opened once its Mac lists the tab.
    public var pendingOpen: PendingOpen?
    /// Where this device receives push notifications, once iOS said.
    @ObservationIgnored public private(set) var pushRegistration: PushRegistration?

    @ObservationIgnored private let store: PairedServerStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored public let clientId: ClientId
    @ObservationIgnored private var active = false
    @ObservationIgnored private var settleWaiter: (id: Int, continuation: CheckedContinuation<Void, Never>)?
    @ObservationIgnored private var settleWaits = 0

    public init(store: PairedServerStore = PairedServerStore(), defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        clientId = Self.clientId(defaults)
        servers = store.load().sorted { $0.pairedAt < $1.pairedAt }
            .map { ServerModel(server: $0, store: store, clientId: clientId) }
        for server in servers { follow(server) }
    }

    private func follow(_ server: ServerModel) {
        server.onWorkSettled = { [weak self] in self?.workSettled() }
        server.pushRegistration = pushRegistration
    }

    /// iOS gave this device a push token: every paired Mac learns it.
    public func pushRegistrationChanged(_ registration: PushRegistration?) {
        pushRegistration = registration
        for server in servers { server.pushRegistration = registration }
    }

    /// One id for this installation, so the server recognizes reconnects.
    private static func clientId(_ defaults: UserDefaults) -> ClientId {
        let key = "clientId"
        if let value = defaults.string(forKey: key), let uuid = UUID(uuidString: value) { return ClientId(uuid: uuid) }
        let id = ClientId()
        defaults.set(id.uuid.uuidString, forKey: key)
        return id
    }

    public func server(_ id: ServerId) -> ServerModel? { servers.first { $0.id == id } }

    /// The app came to the foreground: connect everything.
    public func resume() {
        active = true
        for server in servers { server.start() }
    }

    /// The app went to the background: let go of connections iOS would cut anyway.
    public func suspend() {
        active = false
        for server in servers { server.suspend() }
    }

    /// Waits, at most `timeout`, until every Mac has taken the changes and
    /// messages on their way to it, so leaving the app doesn't hold them back.
    public func finishWork(timeout: Duration) async {
        guard servers.contains(where: \.hasWorkInFlight) else { return }
        resumeSettled()
        settleWaits += 1
        let id = settleWaits
        await withCheckedContinuation { continuation in
            settleWaiter = (id, continuation)
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.resumeSettled(id)
            }
        }
    }

    private func workSettled() {
        guard !servers.contains(where: \.hasWorkInFlight) else { return }
        resumeSettled()
    }

    /// Ends the wait `id`, or whichever waits.
    private func resumeSettled(_ id: Int? = nil) {
        guard let waiter = settleWaiter, id == nil || waiter.id == id else { return }
        settleWaiter = nil
        waiter.continuation.resume()
    }

    /// The network changed; don't wait out a backoff, nor on a connection it left dead.
    public func networkChanged() {
        for server in servers { server.networkChanged() }
    }

    /// Pairs with the Mac a `tab://pair` link names.
    @discardableResult
    public func pair(link: String, deviceName: String) async throws -> ServerModel {
        let invite: PairingInvite
        do {
            invite = try PairingInvite(link: link.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            throw ConnectError.failed("That isn't a Tab pairing code.")
        }
        let (server, token, client) = try await Connector.pair(invite, deviceName: deviceName, clientId: clientId)
        // Pairing ends this connection's admission; the model connects afresh.
        client.close()
        try store.save(server, token: token)
        if let existing = servers.firstIndex(where: { $0.id == server.id }) {
            servers[existing].suspend()
            servers.remove(at: existing)
        }
        let model = ServerModel(server: server, store: store, clientId: clientId)
        follow(model)
        servers.append(model)
        if active { model.start() }
        return model
    }

    public func forget(_ id: ServerId) {
        server(id)?.suspend()
        server(id)?.forgetCache()
        SetupApprovals(defaults: defaults).forget(server: id)
        servers.removeAll { $0.id == id }
        store.remove(id)
        workSettled()
    }
}

/// The pane a tapped notification asks to show.
public struct PendingOpen: Hashable, Sendable {
    public var server: ServerId
    public var session: SessionId
    /// The approval request the notification shows, which its Allow and Deny answer.
    public var request: String?

    public init(server: ServerId, session: SessionId, request: String? = nil) {
        self.server = server
        self.session = session
        self.request = request
    }

    /// Reads a push notification's `server`, `session` and, for an approval, `request`.
    public init?(userInfo: [AnyHashable: Any]) {
        guard let server = (userInfo["server"] as? String).flatMap(UUID.init(uuidString:)),
              let session = (userInfo["session"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
        self.init(server: ServerId(uuid: server), session: SessionId(uuid: session), request: Self.request(in: userInfo))
    }
}
