import CryptoKit
import Foundation
import Network
import Security
import TabConnection
import TabProtocol

/// A TLS connection to a Tab server as a blocking `ByteStream`. It trusts
/// only the certificate whose SHA-256 the pairing link named: the server's
/// certificate is self-signed and names no host, so the fingerprint is the
/// whole check.
///
/// `read` and `write` block until Network.framework completes them, so call
/// them from `FrameConnection`'s threads, never from `queue`.
final class TLSStream: ByteStream, @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    /// Bytes received beyond what the last read could take.
    private var leftover = Data()
    /// Bumped on `queue` whenever viability changes, so only the latest loss closes the connection.
    private var viabilityChanges = 0

    /// How long a connection may stay without a usable path before it's closed,
    /// so a dead link reconnects at once instead of waiting out TCP's timeouts.
    static let unviableGrace: TimeInterval = 4

    private init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    /// Opens a connection to `host` and finishes the TLS handshake, or throws
    /// within `timeout`.
    static func open(host: String, port: UInt16, fingerprint: Data, timeout: TimeInterval) async throws -> TLSStream {
        let (port, fingerprint) = try validated(port: port, fingerprint: fingerprint)
        let queue = DispatchQueue(label: "tabios.tls.\(host)")
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port,
                                      using: parameters(fingerprint: fingerprint, queue: queue))
        let stream = TLSStream(connection: connection, queue: queue)
        try await stream.start(timeout: timeout)
        return stream
    }

    /// The port to connect to and the SHA-256 fingerprint to pin: a port of
    /// 0 or a fingerprint that isn't 32 bytes is refused, never defaulted.
    static func validated(port: UInt16, fingerprint: Data) throws -> (NWEndpoint.Port, Data) {
        guard port != 0, let endpoint = NWEndpoint.Port(rawValue: port) else {
            throw ConnectError.failed("The pairing names no port to connect to.")
        }
        guard fingerprint.count == 32 else {
            throw ConnectError.failed("The pairing's certificate fingerprint isn't valid.")
        }
        return (endpoint, fingerprint)
    }

    private static func parameters(fingerprint: Data, queue: DispatchQueue) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_verify_block(security, { _, trust, complete in
            complete(certificateFingerprint(sec_trust_copy_ref(trust).takeRetainedValue()) == fingerprint)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        // The server has no idle timeout; keepalives find a dead Wi-Fi link.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.serviceClass = .responsiveData
        return parameters
    }

    /// The SHA-256 of the leaf certificate's DER bytes.
    static func certificateFingerprint(_ trust: SecTrust) -> Data? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            return nil
        }
        return Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
    }

    private func start(timeout: TimeInterval) async throws {
        let once = Once()
        connection.viabilityUpdateHandler = { [weak self] viable in
            self?.viabilityChanged(viable)
        }
        // Cancelling the task cancels the connection, which ends the wait below.
        try await withTaskCancellationHandler {
            try await waitUntilReady(timeout: timeout, once: once)
        } onCancel: { [connection] in
            connection.cancel()
        }
    }

    private func waitUntilReady(timeout: TimeInterval, once: Once) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready:
                    once.run { continuation.resume() }
                case .failed(let error), .waiting(let error):
                    // `waiting` means unreachable for now; another host may answer.
                    // Once ready, cancelling wakes blocked reads and writes, so the
                    // client reconnects at once instead of after TCP's timeouts.
                    connection.cancel()
                    once.run { continuation.resume(throwing: ClientError.transport(error.localizedDescription)) }
                case .cancelled:
                    once.run { continuation.resume(throwing: ClientError.disconnected) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [connection] in
                once.run {
                    connection.cancel()
                    continuation.resume(throwing: ClientError.timeout)
                }
            }
        }
    }

    /// Runs on `queue`. A path that stays unusable, such as Wi-Fi dropping
    /// under a live connection, closes it after a short grace.
    private func viabilityChanged(_ viable: Bool) {
        viabilityChanges += 1
        guard !viable else { return }
        let change = viabilityChanges
        queue.asyncAfter(deadline: .now() + Self.unviableGrace) { [weak self] in
            guard let self, self.viabilityChanges == change, self.connection.state == .ready else { return }
            self.connection.cancel()
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard buffer.count > 0 else { return 0 }
        if let count = takeLeftover(into: buffer) { return count }
        let semaphore = DispatchSemaphore(value: 0)
        var received: Data?
        var failure: NWError?
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, _, error in
            received = data
            failure = error
            semaphore.signal()
        }
        semaphore.wait()
        if let data = received, !data.isEmpty {
            let count = min(data.count, buffer.count)
            data.copyBytes(to: buffer.bindMemory(to: UInt8.self), count: count)
            if count < data.count {
                lock.withLock { leftover.append(data.dropFirst(count)) }
            }
            return count
        }
        if let failure { throw ClientError.transport(failure.localizedDescription) }
        // A receive for at least one byte only comes back empty when the peer closed.
        return 0
    }

    private func takeLeftover(into buffer: UnsafeMutableRawBufferPointer) -> Int? {
        lock.withLock {
            guard !leftover.isEmpty else { return nil }
            let count = min(leftover.count, buffer.count)
            leftover.copyBytes(to: buffer.bindMemory(to: UInt8.self), count: count)
            leftover.removeFirst(count)
            return count
        }
    }

    func write(_ data: Data) throws {
        let semaphore = DispatchSemaphore(value: 0)
        var failure: NWError?
        connection.send(content: data, completion: .contentProcessed { error in
            failure = error
            semaphore.signal()
        })
        semaphore.wait()
        if let failure { throw ClientError.transport(failure.localizedDescription) }
    }

    func close() {
        connection.cancel()
    }
}

/// Runs a block at most once, from any thread.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        let first = lock.withLock {
            defer { done = true }
            return !done
        }
        if first { body() }
    }
}
