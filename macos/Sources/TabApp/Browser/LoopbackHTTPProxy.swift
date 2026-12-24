import Foundation
import Network
import TabClient
import TabProtocol

/// Rewrites HTTP/1.x headers on a remote browser's reserved loopback tunnel
/// (`localhost.tab-remote`, `127.0.0.1.tab-remote`, `ip6-localhost.tab-remote`)
/// so dev servers with host-header checks (Vite, Astro, Next.js, Webpack,
/// Rails, Django) see the real loopback `Host`, `Origin` and `Referer`, while
/// WebKit sees matching `.tab-remote` `Location` and CORS response headers.
/// Non-HTTP connections (such as TLS) and upgraded connections (such as
/// WebSocket after `101 Switching Protocols`) pass through untouched.
enum LoopbackHTTPProxy {
    static let maxHeaderBytes = 128 * 1024
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
    private static let lineTerminator = Data([0x0D, 0x0A]) // \r\n
    private static let httpResponsePrefix = Data("HTTP/1.".utf8)

    /// Rewrites a `Host` header value from a reserved `.tab-remote` name back to
    /// the server's loopback address, preserving any `:port`.
    static func unproxiedHostHeader(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return value }
        let hostPart: String
        let portPart: String
        if let colon = trimmed.lastIndex(of: ":"),
           !trimmed[trimmed.index(after: colon)...].isEmpty,
           trimmed[trimmed.index(after: colon)...].allSatisfy(\.isASCII),
           trimmed[trimmed.index(after: colon)...].allSatisfy(\.isNumber) {
            hostPart = String(trimmed[..<colon])
            portPart = String(trimmed[colon...])
        } else {
            hostPart = trimmed
            portPart = ""
        }
        guard RemoteLoopback.isReserved(hostPart) else { return value }
        let real = RemoteLoopback.serverHost(hostPart)
        let formatted = real.contains(":") ? "[\(real)]" : real
        return formatted + portPart
    }

    // MARK: Chunked transfer framing

    /// Tracks HTTP/1.1 chunked body boundaries while streaming bytes verbatim.
    struct ChunkedBody {
        enum Phase: Equatable {
            case sizeLine
            case data(remaining: Int)
            case dataCRLF(remaining: Int)
            case trailers(atLineStart: Bool, pendingCR: Bool)
            case done
        }

        private(set) var phase: Phase = .sizeLine
        private var sizeLine = Data()

        /// Consumes chunked body bytes from `input` and returns the slice to
        /// forward verbatim plus whether the chunked message ended.
        mutating func feed(_ input: inout Data) -> (output: Data, done: Bool) {
            var out = Data()
            while !input.isEmpty, phase != .done {
                switch phase {
                case .sizeLine:
                    let byte = input.removeFirst()
                    sizeLine.append(byte)
                    out.append(byte)
                    if sizeLine.count > 4096 {
                        // Malformed chunk header; caller should fall back to passthrough.
                        phase = .done
                        return (out, false)
                    }
                    if sizeLine.count >= 2,
                       sizeLine[sizeLine.count - 2] == 0x0D,
                       sizeLine[sizeLine.count - 1] == 0x0A {
                        let line = String(decoding: sizeLine.dropLast(2), as: UTF8.self)
                        sizeLine.removeAll(keepingCapacity: true)
                        let hexPart = line.split(separator: ";", maxSplits: 1).first
                            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                        guard let size = Int(hexPart, radix: 16), size >= 0 else {
                            phase = .done
                            return (out, false)
                        }
                        phase = size == 0 ? .trailers(atLineStart: true, pendingCR: false) : .data(remaining: size)
                    }
                case .data(let remaining):
                    let take = min(remaining, input.count)
                    out.append(input.prefix(take))
                    input.removeFirst(take)
                    let left = remaining - take
                    phase = left == 0 ? .dataCRLF(remaining: 2) : .data(remaining: left)
                case .dataCRLF(let remaining):
                    let take = min(remaining, input.count)
                    out.append(input.prefix(take))
                    input.removeFirst(take)
                    let left = remaining - take
                    phase = left == 0 ? .sizeLine : .dataCRLF(remaining: left)
                case .trailers(let atLineStart, let pendingCR):
                    let byte = input.removeFirst()
                    out.append(byte)
                    if pendingCR, byte == 0x0A {
                        if atLineStart {
                            phase = .done
                        } else {
                            phase = .trailers(atLineStart: true, pendingCR: false)
                        }
                    } else if byte == 0x0D {
                        phase = .trailers(atLineStart: atLineStart, pendingCR: true)
                    } else {
                        phase = .trailers(atLineStart: false, pendingCR: false)
                    }
                case .done:
                    break
                }
            }
            return (out, phase == .done)
        }
    }

    // MARK: Request rewriter (browser -> server)

    /// Rewrites HTTP/1.x request headers on one connection, preserving body
    /// streaming and falling back to raw passthrough for non-HTTP or upgraded
    /// connections.
    struct RequestRewriter {
        enum Mode {
            case headers(first: Bool)
            case fixedBody(remaining: Int)
            case chunked(ChunkedBody)
            case passthrough
        }

        private(set) var mode: Mode = .headers(first: true)
        private var buffer = Data()

        /// Feeds bytes from the browser and returns bytes to write to the tunnel.
        /// `onRequest` is called once per HTTP request with whether it was `HEAD`.
        mutating func feed(_ chunk: Data, onRequest: (Bool) -> Void = { _ in }) -> Data {
            guard !chunk.isEmpty else { return Data() }
            if case .passthrough = mode { return chunk }
            buffer.append(chunk)
            var out = Data()
            while !buffer.isEmpty {
                switch mode {
                case .passthrough:
                    out.append(buffer)
                    buffer.removeAll()
                    return out
                case .fixedBody(let remaining):
                    let take = min(remaining, buffer.count)
                    out.append(buffer.prefix(take))
                    buffer.removeFirst(take)
                    let left = remaining - take
                    mode = left == 0 ? .headers(first: false) : .fixedBody(remaining: left)
                case .chunked(var chunked):
                    let (emitted, done) = chunked.feed(&buffer)
                    out.append(emitted)
                    if done {
                        mode = .headers(first: false)
                    } else if chunked.phase == .done {
                        // Malformed chunk framing; stop parsing and forward everything raw.
                        mode = .passthrough
                    } else {
                        mode = .chunked(chunked)
                        return out
                    }
                case .headers(let first):
                    if first, !Self.looksLikeHTTPRequestPrefix(buffer) {
                        mode = .passthrough
                        continue
                    }
                    guard let range = buffer.range(of: LoopbackHTTPProxy.headerTerminator) else {
                        if buffer.count > LoopbackHTTPProxy.maxHeaderBytes {
                            mode = .passthrough
                            continue
                        }
                        return out
                    }
                    let headerData = Data(buffer[..<range.lowerBound])
                    buffer.removeSubrange(..<range.upperBound)
                    guard let parsed = Self.rewriteRequestHeaderBlock(headerData) else {
                        out.append(headerData)
                        out.append(LoopbackHTTPProxy.headerTerminator)
                        mode = .passthrough
                        continue
                    }
                    onRequest(parsed.isHead)
                    out.append(parsed.rewritten)
                    if parsed.upgrade {
                        mode = .passthrough
                    } else if parsed.chunked {
                        mode = .chunked(ChunkedBody())
                    } else if parsed.contentLength > 0 {
                        mode = .fixedBody(remaining: parsed.contentLength)
                    } else {
                        mode = .headers(first: false)
                    }
                }
            }
            return out
        }

        /// Quickly rejects non-HTTP protocols (such as TLS ClientHello `0x16`) on
        /// the first byte so they never wait for `\r\n\r\n`.
        private static func looksLikeHTTPRequestPrefix(_ data: Data) -> Bool {
            var seenSpace = false
            for byte in data.prefix(16) {
                if byte == 0x20 { // space after method
                    seenSpace = true
                    break
                }
                guard byte >= 0x41, byte <= 0x5A else { return false } // A-Z
            }
            if !seenSpace && data.count >= 16 { return false }
            return true
        }

        private struct RewrittenRequest {
            let rewritten: Data
            let isHead: Bool
            let chunked: Bool
            let contentLength: Int
            let upgrade: Bool
        }

        private static func rewriteRequestHeaderBlock(_ data: Data) -> RewrittenRequest? {
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            let lines = text.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { return nil }
            let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return nil }
            let isHead = parts[0] == "HEAD"

            var chunked = false
            var contentLength = 0
            var upgrade = false
            var outputLines: [String] = [requestLine]
            outputLines.reserveCapacity(lines.count)

            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else {
                    outputLines.append(line)
                    continue
                }
                let name = line[..<colon]
                let lower = name.lowercased()
                let rawValue = line[line.index(after: colon)...]
                let trimmed = rawValue.trimmingCharacters(in: .whitespaces)
                switch lower {
                case "host":
                    outputLines.append("\(name): \(LoopbackHTTPProxy.unproxiedHostHeader(trimmed))")
                case "origin":
                    outputLines.append("\(name): \(RemoteLoopback.unproxied(trimmed))")
                case "referer":
                    outputLines.append("\(name): \(RemoteLoopback.unproxied(trimmed))")
                case "transfer-encoding":
                    if trimmed.lowercased().contains("chunked") { chunked = true }
                    outputLines.append(line)
                case "content-length":
                    if let parsed = Int(trimmed), parsed >= 0 { contentLength = parsed }
                    outputLines.append(line)
                case "upgrade":
                    if !trimmed.isEmpty { upgrade = true }
                    outputLines.append(line)
                default:
                    outputLines.append(line)
                }
            }
            let joined = outputLines.joined(separator: "\r\n") + "\r\n\r\n"
            return RewrittenRequest(rewritten: Data(joined.utf8), isHead: isHead, chunked: chunked,
                                    contentLength: contentLength, upgrade: upgrade)
        }
    }

    // MARK: Response rewriter (server -> browser)

    /// Rewrites loopback `Location` and `Access-Control-Allow-Origin` response
    /// headers back to `.tab-remote` names so redirects and cross-port CORS work
    /// inside WebKit's remote loopback sandbox.
    struct ResponseRewriter {
        enum Mode {
            case headers
            case fixedBody(remaining: Int)
            case chunked(ChunkedBody)
            case passthrough
        }

        private(set) var mode: Mode = .headers
        private var buffer = Data()

        mutating func feed(_ chunk: Data, popIsHead: () -> Bool = { false }) -> Data {
            guard !chunk.isEmpty else { return Data() }
            if case .passthrough = mode { return chunk }
            buffer.append(chunk)
            var out = Data()
            while !buffer.isEmpty {
                switch mode {
                case .passthrough:
                    out.append(buffer)
                    buffer.removeAll()
                    return out
                case .fixedBody(let remaining):
                    let take = min(remaining, buffer.count)
                    out.append(buffer.prefix(take))
                    buffer.removeFirst(take)
                    let left = remaining - take
                    mode = left == 0 ? .headers : .fixedBody(remaining: left)
                case .chunked(var chunked):
                    let (emitted, done) = chunked.feed(&buffer)
                    out.append(emitted)
                    if done {
                        mode = .headers
                    } else if chunked.phase == .done {
                        mode = .passthrough
                    } else {
                        mode = .chunked(chunked)
                        return out
                    }
                case .headers:
                    if !Self.looksLikeHTTPResponsePrefix(buffer) {
                        mode = .passthrough
                        continue
                    }
                    guard let range = buffer.range(of: LoopbackHTTPProxy.headerTerminator) else {
                        if buffer.count > LoopbackHTTPProxy.maxHeaderBytes {
                            mode = .passthrough
                            continue
                        }
                        return out
                    }
                    let headerData = Data(buffer[..<range.lowerBound])
                    buffer.removeSubrange(..<range.upperBound)
                    guard let parsed = Self.rewriteResponseHeaderBlock(headerData) else {
                        out.append(headerData)
                        out.append(LoopbackHTTPProxy.headerTerminator)
                        mode = .passthrough
                        continue
                    }
                    out.append(parsed.rewritten)
                    if parsed.status == 101 {
                        _ = popIsHead()
                        mode = .passthrough
                    } else if parsed.status >= 100 && parsed.status < 200 {
                        mode = .headers
                    } else {
                        let isHead = popIsHead()
                        if isHead || parsed.status == 204 || parsed.status == 304 {
                            mode = .headers
                        } else if parsed.chunked {
                            mode = .chunked(ChunkedBody())
                        } else if let length = parsed.contentLength {
                            mode = length > 0 ? .fixedBody(remaining: length) : .headers
                        } else {
                            // EOF-delimited HTTP/1.x body (e.g. SSE or Connection: close).
                            mode = .passthrough
                        }
                    }
                }
            }
            return out
        }

        private static func looksLikeHTTPResponsePrefix(_ data: Data) -> Bool {
            let prefix = LoopbackHTTPProxy.httpResponsePrefix
            let count = min(data.count, prefix.count)
            return data.prefix(count) == prefix.prefix(count)
        }

        private struct RewrittenResponse {
            let rewritten: Data
            let status: Int
            let chunked: Bool
            let contentLength: Int?
        }

        private static func rewriteResponseHeaderBlock(_ data: Data) -> RewrittenResponse? {
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            let lines = text.components(separatedBy: "\r\n")
            guard let statusLine = lines.first else { return nil }
            let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), let status = Int(parts[1]) else { return nil }

            var chunked = false
            var contentLength: Int?
            var outputLines: [String] = [statusLine]
            outputLines.reserveCapacity(lines.count)

            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else {
                    outputLines.append(line)
                    continue
                }
                let name = line[..<colon]
                let lower = name.lowercased()
                let trimmed = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                switch lower {
                case "location":
                    outputLines.append("\(name): \(RemoteLoopback.proxied(trimmed))")
                case "access-control-allow-origin":
                    outputLines.append("\(name): \(RemoteLoopback.proxied(trimmed))")
                case "transfer-encoding":
                    if trimmed.lowercased().contains("chunked") { chunked = true }
                    outputLines.append(line)
                case "content-length":
                    if let parsed = Int(trimmed), parsed >= 0 { contentLength = parsed }
                    outputLines.append(line)
                default:
                    outputLines.append(line)
                }
            }
            let joined = outputLines.joined(separator: "\r\n") + "\r\n\r\n"
            return RewrittenResponse(rewritten: Data(joined.utf8), status: status, chunked: chunked,
                                     contentLength: contentLength)
        }
    }

    // MARK: Bidirectional pump

    /// Pumps `connection` and `tunnel` through `RequestRewriter` and
    /// `ResponseRewriter` so reserved loopback HTTP traffic carries real
    /// loopback headers to the remote server.
    static func run(_ connection: NWConnection, _ tunnel: Tunnel, early: Data = Data()) {
        let state = SharedState()
        Task {
            if !early.isEmpty {
                let rewritten = state.rewriteRequest(early)
                if !rewritten.isEmpty {
                    do {
                        try await tunnel.write(rewritten)
                    } catch {
                        connection.cancel()
                        return
                    }
                }
            }
            upload(connection, tunnel, state: state)
        }
        Task {
            for await chunk in tunnel.bytes {
                let rewritten = state.rewriteResponse(chunk)
                if !rewritten.isEmpty {
                    guard await send(rewritten, on: connection) else {
                        tunnel.close()
                        return
                    }
                }
                tunnel.consumed(chunk.count)
            }
            if tunnel.failure != nil {
                connection.cancel()
            } else {
                connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in })
            }
        }
    }

    private final class SharedState: @unchecked Sendable {
        private let lock = NSLock()
        private var request = RequestRewriter()
        private var response = ResponseRewriter()
        private var pendingHeads: [Bool] = []

        func rewriteRequest(_ data: Data) -> Data {
            lock.withLock {
                request.feed(data) { isHead in pendingHeads.append(isHead) }
            }
        }

        func rewriteResponse(_ data: Data) -> Data {
            lock.withLock {
                response.feed(data) { pendingHeads.isEmpty ? false : pendingHeads.removeFirst() }
            }
        }
    }

    private static func upload(_ connection: NWConnection, _ tunnel: Tunnel, state: SharedState) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Limits.maxStreamChunk) { data, _, complete, error in
            Task {
                if let data, !data.isEmpty {
                    let rewritten = state.rewriteRequest(data)
                    if !rewritten.isEmpty {
                        do {
                            try await tunnel.write(rewritten)
                        } catch {
                            connection.cancel()
                            return
                        }
                    }
                }
                if error != nil {
                    tunnel.close()
                    connection.cancel()
                } else if complete {
                    tunnel.finishWriting()
                } else {
                    upload(connection, tunnel, state: state)
                }
            }
        }
    }

    private static func send(_ data: Data, on connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }
}
