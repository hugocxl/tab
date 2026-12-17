import Darwin
import Foundation
import TabProtocol

/// One connection's tunnels: TCP connections the server makes for the
/// client, such as a remote browser pane loading `localhost:3000`. Everything
/// runs on `queue`; name lookups and connects run on a separate queue, so
/// the connection's reader only hands frames over and never blocks.
///
/// Credit flows both ways: the server reads from a socket only as much as
/// the client granted, and grants the client more as it writes the client's
/// bytes to the socket. A download can't fill the connection's buffers, and a
/// stalled page can't hold up terminals.
final class TunnelTable: @unchecked Sendable {
    private let queue: DispatchQueue
    private let connecting: DispatchQueue
    private let outbox: Outbox
    /// Ends the connection over traffic that breaks the protocol.
    private let violation: @Sendable (String) -> Void
    private let budget: Budget
    private var tunnels: [ChannelId: Tunnel] = [:]
    private var opening = 0
    private var closed = false

    /// Name lookups and connects one connection may run at once, so a client can't tie up
    /// the server's threads with lookups that hang.
    static let maxOpening = 16

    /// Tunnels open or opening across every connection of this server, so many
    /// connections can't together use up its file descriptors.
    final class Budget: @unchecked Sendable {
        static let shared = Budget(limit: 512)
        let limit: Int
        private let lock = NSLock()
        private var used = 0

        init(limit: Int) {
            self.limit = limit
        }

        /// Takes one tunnel's place; false when the server has none left.
        func take() -> Bool {
            lock.withLock {
                guard used < limit else { return false }
                used += 1
                return true
            }
        }

        func give() {
            lock.withLock { used = max(0, used - 1) }
        }

        var inUse: Int { lock.withLock { used } }
    }

    /// How long a name lookup and connect may take together.
    static let connectTimeout: TimeInterval = 10
    /// Credit goes back once this much was written, or the socket caught up.
    private static let creditBatch: UInt32 = 64 * 1024

    init(number: Int, outbox: Outbox, budget: Budget = .shared, violation: @escaping @Sendable (String) -> Void) {
        self.budget = budget
        queue = DispatchQueue(label: "tab.connection.\(number).tunnels", qos: .userInitiated)
        connecting = DispatchQueue(label: "tab.connection.\(number).tunnels.connect", qos: .utility, attributes: .concurrent)
        self.outbox = outbox
        self.violation = violation
    }

    private final class Tunnel {
        let channel: ChannelId
        let descriptor: Int32
        let reader: DispatchSourceRead
        let writer: DispatchSourceWrite
        var readerSuspended = true
        var writerSuspended = true
        /// Bytes the client may still receive.
        var sendCredit = Limits.tunnelWindow
        /// The client's bytes not yet written to the socket.
        var pending: [Data] = []
        var pendingBytes = 0
        /// Bytes written to the socket and not yet granted back.
        var ungranted: UInt32 = 0
        /// The client sends no more.
        var clientEnded = false
        /// The socket sends no more; the client was told.
        var socketEnded = false
        var shutWrite = false

        init(channel: ChannelId, descriptor: Int32, queue: DispatchQueue) {
            self.channel = channel
            self.descriptor = descriptor
            reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            writer = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        }

        /// What the client sent and the server hasn't granted back yet.
        var outstanding: Int { pendingBytes + Int(ungranted) }
    }

    // MARK: Requests

    /// Connects to `host:port` and replies with the tunnel's channel or why
    /// it failed. `channel` allocates the channel once connected.
    func open(host: String, port: UInt16, channel: @escaping @Sendable () -> ChannelId,
              reply: @escaping @Sendable (ReplyBody) -> Void) {
        queue.async { [self] in
            guard !closed else { return }
            guard tunnels.count + opening < Limits.maxTunnelsPerConnection, opening < Self.maxOpening,
                  budget.take() else {
                reply(.tunnelFailed(.tooMany))
                return
            }
            opening += 1
            connecting.async { [self] in
                let result = Self.connect(host: host, port: port, timeout: Self.connectTimeout)
                queue.async { [self] in
                    opening -= 1
                    switch result {
                    case .failure(let failure):
                        budget.give()
                        reply(.tunnelFailed(failure))
                    case .success(let descriptor):
                        guard !closed else {
                            budget.give()
                            Darwin.close(descriptor)
                            return
                        }
                        start(descriptor, channel: channel(), reply: reply)
                    }
                }
            }
        }
    }

    private func start(_ descriptor: Int32, channel: ChannelId, reply: (ReplyBody) -> Void) {
        let tunnel = Tunnel(channel: channel, descriptor: descriptor, queue: queue)
        tunnels[channel] = tunnel
        outbox.openStream(channel)
        let cancelled = CancelCount(descriptor)
        tunnel.reader.setEventHandler { [weak self, weak tunnel] in
            guard let self, let tunnel else { return }
            readSocket(tunnel)
        }
        tunnel.writer.setEventHandler { [weak self, weak tunnel] in
            guard let self, let tunnel else { return }
            writeSocket(tunnel)
        }
        tunnel.reader.setCancelHandler { cancelled.done() }
        tunnel.writer.setCancelHandler { cancelled.done() }
        // The reply goes first: the client knows the channel before any bytes on it.
        reply(.tunnelOpened(channel: channel))
        resumeReader(tunnel)
    }

    /// The client freed the tunnel.
    func close(_ channel: ChannelId) {
        queue.async { [self] in
            guard let tunnel = tunnels.removeValue(forKey: channel) else { return }
            outbox.closeStream(channel)
            free(tunnel)
        }
    }

    /// The connection ended: every tunnel closes.
    func closeAll() {
        queue.async { [self] in
            closed = true
            for tunnel in tunnels.values { free(tunnel) }
            tunnels = [:]
        }
    }

    // MARK: From the client

    /// Bytes for the socket.
    func received(_ data: Data, on channel: ChannelId) {
        queue.async { [self] in
            guard let tunnel = tunnels[channel] else { return }
            guard !tunnel.clientEnded, data.count <= Limits.maxStreamChunk,
                  tunnel.outstanding + data.count <= Int(Limits.tunnelWindow) else {
                violation("Tunnel \(channel) sent past its window")
                return
            }
            guard !data.isEmpty else { return }
            tunnel.pending.append(data)
            tunnel.pendingBytes += data.count
            resumeWriter(tunnel)
        }
    }

    /// The client wrote `bytes` more to its socket.
    func credit(_ bytes: UInt32, on channel: ChannelId) {
        queue.async { [self] in
            guard let tunnel = tunnels[channel] else { return }
            tunnel.sendCredit = min(Limits.tunnelWindow, tunnel.sendCredit &+ bytes)
            if !tunnel.socketEnded { resumeReader(tunnel) }
        }
    }

    /// The client sends no more; the socket's write side shuts once its bytes are out.
    func clientEnded(_ channel: ChannelId) {
        queue.async { [self] in
            guard let tunnel = tunnels[channel], !tunnel.clientEnded else { return }
            tunnel.clientEnded = true
            if tunnel.pending.isEmpty { shutWrite(tunnel) }
        }
    }

    // MARK: Sockets

    private func readSocket(_ tunnel: Tunnel) {
        let wanted = min(Int(tunnel.sendCredit), Limits.maxStreamChunk)
        guard wanted > 0 else {
            suspendReader(tunnel)
            return
        }
        var buffer = Data(count: wanted)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(tunnel.descriptor, $0.baseAddress, wanted) }
        if count > 0 {
            buffer.count = count
            tunnel.sendCredit -= UInt32(count)
            outbox.push(stream: buffer, on: tunnel.channel)
            if tunnel.sendCredit == 0 { suspendReader(tunnel) }
        } else if count == 0 {
            tunnel.socketEnded = true
            suspendReader(tunnel)
            outbox.push(streamMessage: .streamEnd, on: tunnel.channel)
            finishIfDone(tunnel)
        } else if errno != EAGAIN, errno != EINTR {
            fail(tunnel, .failed)
        }
    }

    private func writeSocket(_ tunnel: Tunnel) {
        var written: UInt32 = 0
        while let first = tunnel.pending.first {
            let count = first.withUnsafeBytes { send(tunnel.descriptor, $0.baseAddress, first.count, 0) }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { break }
                fail(tunnel, .failed)
                return
            }
            written += UInt32(count)
            tunnel.pendingBytes -= count
            if count == first.count {
                tunnel.pending.removeFirst()
            } else {
                tunnel.pending[0] = first.dropFirst(count)
                break
            }
        }
        tunnel.ungranted += written
        let caughtUp = tunnel.pending.isEmpty
        if tunnel.ungranted > 0, caughtUp || tunnel.ungranted >= Self.creditBatch {
            outbox.push(.credit(tunnel.ungranted), on: tunnel.channel)
            tunnel.ungranted = 0
        }
        guard caughtUp else { return }
        suspendWriter(tunnel)
        if tunnel.clientEnded { shutWrite(tunnel) }
    }

    private func shutWrite(_ tunnel: Tunnel) {
        guard !tunnel.shutWrite else { return }
        tunnel.shutWrite = true
        shutdown(tunnel.descriptor, SHUT_WR)
        finishIfDone(tunnel)
    }

    /// Both directions ended: the server frees the channel.
    private func finishIfDone(_ tunnel: Tunnel) {
        guard tunnel.socketEnded, tunnel.shutWrite, tunnels[tunnel.channel] === tunnel else { return }
        tunnels[tunnel.channel] = nil
        outbox.push(streamMessage: .streamClosed(nil), on: tunnel.channel)
        outbox.closeStream(tunnel.channel, flush: true)
        free(tunnel)
    }

    private func fail(_ tunnel: Tunnel, _ failure: TunnelFailure) {
        guard tunnels[tunnel.channel] === tunnel else { return }
        tunnels[tunnel.channel] = nil
        outbox.push(streamMessage: .streamClosed(failure), on: tunnel.channel)
        outbox.closeStream(tunnel.channel, flush: true)
        free(tunnel)
    }

    /// Cancels the sources; the last cancel handler closes the socket. Called once
    /// per tunnel, after it left `tunnels`.
    private func free(_ tunnel: Tunnel) {
        budget.give()
        tunnel.reader.cancel()
        tunnel.writer.cancel()
        resumeReader(tunnel)
        resumeWriter(tunnel)
    }

    private func resumeReader(_ tunnel: Tunnel) {
        guard tunnel.readerSuspended else { return }
        tunnel.readerSuspended = false
        tunnel.reader.resume()
    }

    private func suspendReader(_ tunnel: Tunnel) {
        guard !tunnel.readerSuspended, !tunnel.reader.isCancelled else { return }
        tunnel.readerSuspended = true
        tunnel.reader.suspend()
    }

    private func resumeWriter(_ tunnel: Tunnel) {
        guard tunnel.writerSuspended else { return }
        tunnel.writerSuspended = false
        tunnel.writer.resume()
    }

    private func suspendWriter(_ tunnel: Tunnel) {
        guard !tunnel.writerSuspended, !tunnel.writer.isCancelled else { return }
        tunnel.writerSuspended = true
        tunnel.writer.suspend()
    }

    // MARK: Connecting

    /// Resolves `host` on this computer and connects to the first address
    /// that answers, within `timeout`. Blocks; call on `connecting`.
    static func connect(host: String, port: UInt16, timeout: TimeInterval) -> Result<Int32, TunnelFailure> {
        let deadline = Date().addingTimeInterval(timeout)
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_ADDRCONFIG
        var list: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &list)
        guard status == 0, let first = list else {
            return .failure(status == EAI_NONAME || status == EAI_NODATA ? .nameNotFound : .unreachable)
        }
        defer { freeaddrinfo(list) }
        var failure = TunnelFailure.unreachable
        var entry: UnsafeMutablePointer<addrinfo>? = first
        while let address = entry {
            entry = address.pointee.ai_next
            // Checked after the lookup, so a name that resolves to a metadata service
            // (DNS rebinding) is refused like the address itself.
            if let sockaddr = address.pointee.ai_addr, isRefused(sockaddr) {
                failure = .unreachable
                continue
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return .failure(.timedOut) }
            switch connect(address.pointee, timeout: remaining) {
            case .success(let descriptor): return .success(descriptor)
            case .failure(let reason): failure = reason
            }
        }
        return .failure(failure)
    }

    private static func connect(_ address: addrinfo, timeout: TimeInterval) -> Result<Int32, TunnelFailure> {
        let descriptor = socket(address.ai_family, address.ai_socktype, address.ai_protocol)
        guard descriptor >= 0 else { return .failure(.failed) }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        var code: Int32 = 0
        if Darwin.connect(descriptor, address.ai_addr, address.ai_addrlen) != 0 {
            code = errno
            if code == EINPROGRESS {
                code = waitForConnect(descriptor, timeout: timeout)
            }
        }
        guard code != 0 else { return .success(descriptor) }
        Darwin.close(descriptor)
        switch code {
        case ECONNREFUSED: return .failure(.refused)
        case ETIMEDOUT: return .failure(.timedOut)
        case ENETUNREACH, EHOSTUNREACH, EADDRNOTAVAIL, ENETDOWN, EHOSTDOWN: return .failure(.unreachable)
        default: return .failure(.failed)
        }
    }
}

extension TunnelTable {
    /// Waits for a non-blocking connect to finish: 0 once connected, else why not. A
    /// signal restarts the wait with the time left; a failed `poll` is a failed connect.
    static func waitForConnect(_ descriptor: Int32, timeout: TimeInterval,
                               poll: (inout pollfd, Int32) -> Int32 = { Darwin.poll(&$0, 1, $1) }) -> Int32 {
        let deadline = Date().addingTimeInterval(timeout)
        var poller = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return ETIMEDOUT }
            poller.revents = 0
            let ready = poll(&poller, Int32(min(Double(Int32.max), max(1, remaining * 1000))))
            if ready < 0 {
                let code = errno
                if code == EINTR { continue }
                return code == 0 ? ECONNABORTED : code
            }
            if ready == 0 { return ETIMEDOUT }
            var code: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &code, &length) == 0 else { return errno == 0 ? ECONNABORTED : errno }
            if code == 0, poller.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0, poller.revents & Int16(POLLOUT) == 0 {
                return ECONNABORTED
            }
            return code
        }
    }

    /// Whether a resolved address is one a tunnel never reaches: link-local addresses,
    /// where cloud metadata services such as 169.254.169.254 answer, in IPv4, IPv6 and
    /// IPv4-mapped or NAT64 form, and AWS's IPv6 metadata address `fd00:ec2::254`.
    static func isRefused(_ address: UnsafePointer<sockaddr>) -> Bool {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            let ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            return isRefusedIPv4(UInt32(bigEndian: ipv4))
        case AF_INET6:
            let bytes: [UInt8] = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin6_addr) { Array($0) }
            }
            return isRefusedIPv6(bytes)
        default:
            // Only IPv4 and IPv6 are ever connected to.
            return true
        }
    }

    /// `address` in host byte order.
    static func isRefusedIPv4(_ address: UInt32) -> Bool {
        address & 0xFFFF_0000 == 0xA9FE_0000 // 169.254.0.0/16
    }

    static func isRefusedIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return true }
        // fe80::/10, link-local.
        if bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 { return true }
        // fd00:ec2::254, AWS's metadata service.
        let metadata: [UInt8] = [0xFD, 0x00, 0x0E, 0xC2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x02, 0x54]
        if bytes == metadata { return true }
        func ipv4(_ tail: ArraySlice<UInt8>) -> UInt32 {
            tail.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        }
        // ::ffff:a.b.c.d, IPv4-mapped.
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            return isRefusedIPv4(ipv4(bytes[12..<16]))
        }
        // ::a.b.c.d, IPv4-compatible.
        if bytes[0..<12].allSatisfy({ $0 == 0 }) {
            return isRefusedIPv4(ipv4(bytes[12..<16]))
        }
        // 64:ff9b::a.b.c.d, NAT64.
        if bytes[0..<4] == [0x00, 0x64, 0xFF, 0x9B], bytes[4..<12].allSatisfy({ $0 == 0 }) {
            return isRefusedIPv4(ipv4(bytes[12..<16]))
        }
        return false
    }
}

/// Closes a descriptor once both of its sources are cancelled.
private final class CancelCount: @unchecked Sendable {
    private let descriptor: Int32
    private let lock = NSLock()
    private var remaining = 2

    init(_ descriptor: Int32) {
        self.descriptor = descriptor
    }

    func done() {
        let last = lock.withLock {
            remaining -= 1
            return remaining == 0
        }
        if last { Darwin.close(descriptor) }
    }
}
