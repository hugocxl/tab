import Foundation
import TabProtocol
import os

// OpenCode's own HTTP server, as `opencode serve` runs it. Two generations speak it:
// - 1.x (`opencode-ai`): routes at the root (`/global/health`, `/event`, `/session/…`),
//   events as `{type, properties}`, the folder as `?directory=`, its password in
//   `OPENCODE_SERVER_PASSWORD`.
// - 2.x (`@opencode/cli`): routes under `/api` (`/api/info`, `/api/event`, `/api/session/…`),
//   events as `{type, data}`, the folder as `?location[directory]=`, its password in
//   `OPENCODE_PASSWORD`, always required.
// Both take HTTP Basic auth as `opencode:<password>`, UTF-8 encoded. Shapes follow the
// provider source's `packages/provider-opencode/src/server` (versionProbe.ts, v2/OpenCode2Client.ts,
// openCode2Catalog.ts, usageLimits.ts and v2/usageLimits.ts).

/// Which OpenCode server generation answers.
enum OpenCodeGeneration: String, Sendable, Equatable {
    case v1, v2

    /// The variable `opencode serve` reads its password from.
    var passwordVariable: String { self == .v2 ? "OPENCODE_PASSWORD" : "OPENCODE_SERVER_PASSWORD" }
    /// The path of the server's event stream.
    var eventPath: String { self == .v2 ? "/api/event" : "/event" }
}

/// An OpenCode server's generation and version, from its CLI or its own answer.
struct OpenCodeServerInfo: Sendable, Equatable {
    var generation: OpenCodeGeneration
    var version: String

    /// The generation of `version`: 2.x and later speak v2. Nil for text that isn't a version.
    init?(version: String?) {
        guard let version = version.flatMap(AgentProviderVersion.find(in:)),
              let major = version.split(separator: ".").first.flatMap({ Int($0) }) else { return nil }
        self.generation = major >= 2 ? .v2 : .v1
        self.version = version
    }

    init(generation: OpenCodeGeneration, version: String) {
        self.generation = generation
        self.version = version
    }
}

/// A failure talking to OpenCode's server. Its message never carries the URL's credentials
/// or the password header.
struct OpenCodeClientError: LocalizedError, Equatable {
    enum Kind: Equatable { case unreachable, unauthorized, status(Int), notOpenCode, invalidReply, timedOut, silent }
    var kind: Kind
    var message: String
    init(_ kind: Kind, _ message: String) { self.kind = kind; self.message = message }
    var errorDescription: String? { message }

    static let unauthorized = OpenCodeClientError(.unauthorized, "The OpenCode server rejected the server password.")
    static let silent = OpenCodeClientError(.silent, "The OpenCode server stopped sending events.")
}

/// Where an OpenCode server is and how to sign in to it.
struct OpenCodeEndpoint: Sendable, Equatable {
    var baseURL: URL
    var password: String?

    /// The `Authorization` header, UTF-8 Basic as OpenCode's own clients send it.
    var authorization: String? {
        guard let password, !password.isEmpty else { return nil }
        return "Basic " + Data("opencode:\(password)".utf8).base64EncodedString()
    }

    /// `path` under the base URL, with `query` items.
    func url(_ path: String, query: [(String, String)] = []) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        let base = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = base + path
        if !query.isEmpty {
            components.queryItems = (components.queryItems ?? []) + query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        return components.url ?? baseURL
    }

    /// A configured server URL, when it is an absolute http or https URL.
    static func parse(_ text: String?, password: String?) -> OpenCodeEndpoint? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return OpenCodeEndpoint(baseURL: url, password: password?.isEmpty == false ? password : nil)
    }
}

/// One HTTP reply, read whole.
struct OpenCodeHTTPResponse: Sendable {
    var status: Int
    var contentType: String?
    var body: Data

    var json: Any? { body.isEmpty ? nil : try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) }
    var isJSON: Bool { contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "application/json" }
    var ok: Bool { (200..<300).contains(status) }
}

/// A JSON client of one OpenCode server, over `URLSession`. Thread-safe.
final class OpenCodeHTTPClient: @unchecked Sendable {
    let endpoint: OpenCodeEndpoint
    let generation: OpenCodeGeneration
    private let session: URLSession

    /// How long one request may take before it fails.
    var requestTimeout: TimeInterval = 30

    init(endpoint: OpenCodeEndpoint, generation: OpenCodeGeneration) {
        self.endpoint = endpoint
        self.generation = generation
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 24 * 3600
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        configuration.httpMaximumConnectionsPerHost = 16
        session = URLSession(configuration: configuration)
    }

    deinit { session.invalidateAndCancel() }

    /// The query that scopes a request to a project folder.
    func location(_ directory: String?) -> [(String, String)] {
        guard let directory, !directory.isEmpty else { return [] }
        return [(generation == .v2 ? "location[directory]" : "directory", directory)]
    }

    func request(_ method: String, _ path: String, query: [(String, String)] = [], body: Any? = nil,
                 accept: String = "application/json", timeout: TimeInterval? = nil) -> URLRequest {
        var request = URLRequest(url: endpoint.url(path, query: query))
        request.httpMethod = method
        request.timeoutInterval = timeout ?? requestTimeout
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let authorization = endpoint.authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.fragmentsAllowed])
        }
        return request
    }

    /// Sends a request and reads its whole reply, whatever its status.
    func send(_ method: String, _ path: String, query: [(String, String)] = [], body: Any? = nil,
              timeout: TimeInterval? = nil) async throws -> OpenCodeHTTPResponse {
        let request = request(method, path, query: query, body: body, timeout: timeout)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw OpenCodeClientError(.timedOut, "The OpenCode server did not answer in time.")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OpenCodeClientError(.unreachable, "Could not reach the OpenCode server.")
        }
        let http = response as? HTTPURLResponse
        return OpenCodeHTTPResponse(status: http?.statusCode ?? 0,
                                    contentType: http?.value(forHTTPHeaderField: "Content-Type"), body: data)
    }

    /// Sends a request and returns its JSON reply, failing on any status outside 2xx.
    @discardableResult
    func json(_ method: String, _ path: String, query: [(String, String)] = [], body: Any? = nil,
              timeout: TimeInterval? = nil) async throws -> Any? {
        let response = try await send(method, path, query: query, body: body, timeout: timeout)
        guard response.ok else { throw Self.failure(response) }
        return response.json
    }

    /// What a failed reply means, with OpenCode's own message when it sent one.
    static func failure(_ response: OpenCodeHTTPResponse) -> OpenCodeClientError {
        if response.status == 401 { return .unauthorized }
        let object = response.json as? [String: Any]
        let named = (object?["message"] as? String) ?? ((object?["error"] as? [String: Any])?["message"] as? String)
            ?? ((object?["data"] as? [String: Any])?["message"] as? String)
        let message = named.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)) }
        return OpenCodeClientError(.status(response.status),
                                   message.flatMap { $0.isEmpty ? nil : $0 } ?? "The OpenCode server returned HTTP \(response.status).")
    }

    /// Opens the event stream: the bytes of `GET /event` or `/api/event`, scoped to `directory` when given.
    func eventBytes(directory: String? = nil) async throws -> URLSession.AsyncBytes {
        // Longer than the stream's own silence limit, which ends a quiet stream first.
        let request = request("GET", generation.eventPath, query: location(directory), accept: "text/event-stream",
                              timeout: OpenCodeEventStream.silenceTimeout + 15)
        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            bytes.task.cancel()
            throw status == 401 ? .unauthorized : OpenCodeClientError(.status(status), "The OpenCode server returned HTTP \(status).")
        }
        return bytes
    }
}

/// One event from OpenCode's stream, in either generation's envelope.
struct OpenCodeEvent: @unchecked Sendable {
    /// Such as `message.part.updated` (1.x) or `session.text.delta` (2.x).
    var type: String
    /// 1.x's `properties`, or 2.x's `data`.
    var properties: [String: Any]
    /// When the server sent it, in milliseconds, where it says.
    var created: Double?

    /// The session the event belongs to, where it names one.
    var sessionID: String? {
        if let id = properties["sessionID"] as? String { return id }
        if let info = properties["info"] as? [String: Any] {
            // `session.*` events carry the session itself; message events its message.
            if type.hasPrefix("session.") { return info["id"] as? String }
            return info["sessionID"] as? String
        }
        if let part = properties["part"] as? [String: Any] { return part["sessionID"] as? String }
        if let form = properties["form"] as? [String: Any] { return form["sessionID"] as? String }
        if let request = properties["request"] as? [String: Any] { return request["sessionID"] as? String }
        return nil
    }

    /// An event from one SSE frame's data; nil for a frame that isn't an event's JSON. Events
    /// of types this build doesn't know are still returned, for the reader to skip.
    init?(frame: String) {
        guard let data = frame.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        // A directory-wrapped global event: `{directory, payload: {type, properties}}`.
        let envelope = (object["payload"] as? [String: Any]) ?? object
        guard let type = envelope["type"] as? String, !type.isEmpty else { return nil }
        self.type = type
        properties = (envelope["properties"] as? [String: Any]) ?? (envelope["data"] as? [String: Any]) ?? [:]
        created = (envelope["created"] as? NSNumber)?.doubleValue
    }

    init(type: String, properties: [String: Any]) {
        self.type = type
        self.properties = properties
    }
}

/// Splits Server-Sent Events into frames: each frame's `data:` lines joined, as the
/// standard says, ignoring comments (`:` heartbeats), `event:`, `id:` and `retry:`.
struct OpenCodeSSEParser {
    private var line = Data()
    private var data: [String] = []

    /// Feeds bytes; returns the frames they completed.
    mutating func feed<S: Sequence>(_ bytes: S) -> [String] where S.Element == UInt8 {
        var frames: [String] = []
        for byte in bytes {
            if byte == UInt8(ascii: "\n") {
                if let frame = endLine() { frames.append(frame) }
            } else if line.count < 16 * 1024 * 1024 {
                line.append(byte)
            }
        }
        return frames
    }

    private mutating func endLine() -> String? {
        var text = String(decoding: line, as: UTF8.self)
        line.removeAll(keepingCapacity: true)
        if text.hasSuffix("\r") { text.removeLast() }
        if text.isEmpty {
            guard !data.isEmpty else { return nil }
            defer { data.removeAll() }
            return data.joined(separator: "\n")
        }
        if text.hasPrefix(":") { return nil }
        let field: Substring, value: Substring
        if let colon = text.firstIndex(of: ":") {
            field = text[..<colon]
            var rest = text[text.index(after: colon)...]
            if rest.hasPrefix(" ") { rest = rest.dropFirst() }
            value = rest
        } else {
            field = Substring(text)
            value = ""
        }
        if field == "data" { data.append(String(value)) }
        return nil
    }
}

/// Reads a server's event stream until stopped, reconnecting after a dropped or silent
/// stream. OpenCode sends a heartbeat every 10 to 15 seconds, so 45 seconds of silence
/// means the stream is stuck, not idle. Callbacks run on the reader's own task.
final class OpenCodeEventStream: @unchecked Sendable {
    /// How long the stream may say nothing before it is taken for stuck and reopened.
    static let silenceTimeout: TimeInterval = 45

    private let client: OpenCodeHTTPClient
    private let directory: String?
    private let silence: TimeInterval
    private let reconnectDelay: TimeInterval
    private let onEvent: @Sendable (OpenCodeEvent) -> Void
    private let onState: @Sendable (State) -> Void
    private let lock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    enum State: Sendable, Equatable {
        /// Subscribed; events sent from now on arrive.
        case connected
        /// The stream ended or went silent, and is being reopened.
        case reconnecting(String)
        /// It was refused for good, such as a rejected password.
        case failed(String)
    }

    init(client: OpenCodeHTTPClient, directory: String? = nil, silence: TimeInterval = OpenCodeEventStream.silenceTimeout, reconnectDelay: TimeInterval = 0.5,
         onEvent: @escaping @Sendable (OpenCodeEvent) -> Void, onState: @escaping @Sendable (State) -> Void) {
        self.client = client
        self.directory = directory
        self.silence = silence
        self.reconnectDelay = reconnectDelay
        self.onEvent = onEvent
        self.onState = onState
    }

    func start() {
        let task = Task.detached { [self] in await run() }
        lock.withLock { old in
            old?.cancel()
            old = task
        }
    }

    func stop() {
        lock.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    private func run() async {
        var attempt = 0
        while !Task.isCancelled {
            do {
                try await readOnce()
                attempt = 0
                guard !Task.isCancelled else { return }
                onState(.reconnecting("The OpenCode event stream ended."))
            } catch let error as OpenCodeClientError where error.kind == .unauthorized {
                onState(.failed(error.message))
                return
            } catch {
                guard !Task.isCancelled else { return }
                onState(.reconnecting((error as? LocalizedError)?.errorDescription ?? "The OpenCode event stream ended."))
            }
            attempt += 1
            let delay = min(reconnectDelay * Double(1 << min(attempt - 1, 5)), 10)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    /// Reads one connection until it ends, goes silent or the task is cancelled.
    private func readOnce() async throws {
        let bytes = try await client.eventBytes(directory: directory)
        let heard = OSAllocatedUnfairLock(initialState: Date())
        let silence = self.silence
        let reader = bytes.task
        let watchdog = Task.detached {
            while !Task.isCancelled {
                let wait = max(0.05, min(silence / 4, 5))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                if Date().timeIntervalSince(heard.withLock { $0 }) > silence {
                    reader.cancel()
                    return true
                }
            }
            return false
        }
        onState(.connected)
        var parser = OpenCodeSSEParser()
        var buffer: [UInt8] = []
        buffer.reserveCapacity(4096)
        var failure: Error?
        await withTaskCancellationHandler {
            do {
                for try await byte in bytes {
                    buffer.append(byte)
                    // Lines are handed over whole; the byte that ends one flushes the buffer.
                    guard byte == UInt8(ascii: "\n") else { continue }
                    heard.withLock { $0 = Date() }
                    for frame in parser.feed(buffer) {
                        if let event = OpenCodeEvent(frame: frame) { onEvent(event) }
                    }
                    buffer.removeAll(keepingCapacity: true)
                }
            } catch { failure = error }
        } onCancel: { reader.cancel() }
        watchdog.cancel()
        if await watchdog.value { throw OpenCodeClientError.silent }
        if let failure { throw failure }
    }
}

/// Tells OpenCode's generations apart, from the CLI's `--version` or the server's answer.
enum OpenCodeVersionProbe {
    enum ServerAnswer: Equatable {
        case found(OpenCodeServerInfo)
        case unauthorized
        case notOpenCode
    }

    /// `opencode --version`'s output.
    static func classifyCLI(_ output: String) -> OpenCodeServerInfo? {
        OpenCodeServerInfo(version: output.split(whereSeparator: \.isNewline).first.map(String.init) ?? output)
    }

    /// One probe reply: 2.x answers `/api/info` with `{version, pid}`, 1.x `/global/health`
    /// with `{healthy: true, version}`. Other paths can answer with an HTML 200, so only
    /// JSON counts; either generation answers 401 to a wrong password.
    static func classify(path: String, response: OpenCodeHTTPResponse) -> ServerAnswer {
        if response.status == 401 { return .unauthorized }
        guard response.status == 200, response.isJSON, let object = response.json as? [String: Any],
              let version = object["version"] as? String else { return .notOpenCode }
        if path == "/api/info" {
            guard object["pid"] is NSNumber, var info = OpenCodeServerInfo(version: version) else { return .notOpenCode }
            info.generation = .v2
            return .found(info)
        }
        guard object["healthy"] as? Bool == true, let info = OpenCodeServerInfo(version: version) else { return .notOpenCode }
        return .found(info)
    }

    /// Which generation a running server is, asking `/api/info` first, then `/global/health`.
    static func probe(_ endpoint: OpenCodeEndpoint, timeout: TimeInterval = 5) async throws -> OpenCodeServerInfo {
        let client = OpenCodeHTTPClient(endpoint: endpoint, generation: .v2)
        for path in ["/api/info", "/global/health"] {
            let response: OpenCodeHTTPResponse
            do {
                response = try await client.send("GET", path, timeout: timeout)
            } catch let error as OpenCodeClientError where error.kind == .timedOut {
                throw OpenCodeClientError(.timedOut, "Timed out while checking the OpenCode server version.")
            }
            switch classify(path: path, response: response) {
            case .found(let info): return info
            case .unauthorized: throw OpenCodeClientError.unauthorized
            case .notOpenCode: continue
            }
        }
        throw OpenCodeClientError(.notOpenCode, "The server did not identify itself as OpenCode.")
    }
}

/// A model of OpenCode's catalog, from 1.x's `GET /provider` or 2.x's `GET /api/model`.
struct OpenCodeCatalogModel: Sendable, Equatable {
    var providerID: String
    var modelID: String
    var name: String
    var providerName: String?
    /// The reasoning variants it takes, such as `low`, `high` or `max`, in the order given.
    var variants: [String]
    /// Tokens of context it reads: `limit.input`, else `limit.context`.
    var contextWindow: Int?
    /// US dollars per million input and output tokens, at its base tier.
    var inputPrice: Double?
    var outputPrice: Double?
    var deprecated: Bool

    /// The ID OpenCode takes for it: `provider/model`.
    var id: String { providerID + "/" + modelID }

    /// The variant OpenCode uses when none is named: `default` where it lists one, else
    /// the middle of the usual levels it has, else none.
    var defaultVariant: String? {
        if variants.contains("default") { return "default" }
        for level in ["medium", "high", "low"] where variants.contains(level) { return level }
        return nil
    }
}

/// OpenCode's model catalog, read from its server.
enum OpenCodeCatalog {
    /// 1.x's `GET /provider` reply: `{all: [{id, name, models: {id: {…}}}], default: {provider: model}}`.
    /// Returns the models and the default model's ID.
    static func parseV1(_ reply: Any?) -> (models: [OpenCodeCatalogModel], defaultModel: String?) {
        guard let object = reply as? [String: Any] else { return ([], nil) }
        let providers = (object["all"] as? [[String: Any]]) ?? (object["providers"] as? [[String: Any]]) ?? []
        let connected = Set(object["connected"] as? [String] ?? [])
        var models: [OpenCodeCatalogModel] = []
        for provider in providers {
            guard let providerID = provider["id"] as? String, !providerID.isEmpty else { continue }
            // Only signed-in providers can run, when the server says which are.
            if !connected.isEmpty, !connected.contains(providerID) { continue }
            let rows = provider["models"] as? [String: Any] ?? [:]
            for key in rows.keys.sorted() {
                guard let row = rows[key] as? [String: Any] else { continue }
                let modelID = row["id"] as? String ?? key
                let variants = (row["variants"] as? [String: Any]).map { Array($0.keys).sorted(by: variantOrder) } ?? []
                let cost = row["cost"] as? [String: Any]
                models.append(OpenCodeCatalogModel(
                    providerID: providerID, modelID: modelID, name: row["name"] as? String ?? modelID,
                    providerName: provider["name"] as? String, variants: variants,
                    contextWindow: contextWindow(row["limit"]),
                    inputPrice: number(cost?["input"]), outputPrice: number(cost?["output"]),
                    deprecated: (row["status"] as? String) == "deprecated"))
            }
        }
        let defaults = object["default"] as? [String: String] ?? [:]
        let defaultModel = defaults.keys.sorted().lazy.compactMap { provider in defaults[provider].map { provider + "/" + $0 } }
            .first { id in models.contains { $0.id == id } }
        return (models, defaultModel)
    }

    /// 2.x's `GET /api/model` page `{data: [{providerID, id, name, variants: [{id}], cost: [...],
    /// status, limit}]}` and `GET /api/provider` page `{data: [{id, name}]}`.
    static func parseV2(models reply: Any?, providers: Any?) -> [OpenCodeCatalogModel] {
        let rows = ((reply as? [String: Any])?["data"] as? [[String: Any]]) ?? (reply as? [[String: Any]]) ?? []
        let providerRows = ((providers as? [String: Any])?["data"] as? [[String: Any]]) ?? (providers as? [[String: Any]]) ?? []
        var names: [String: String] = [:]
        for row in providerRows { if let id = row["id"] as? String, let name = row["name"] as? String { names[id] = name } }
        return rows.compactMap { row in
            guard let providerID = row["providerID"] as? String, let modelID = row["id"] as? String,
                  !providerID.isEmpty, !modelID.isEmpty else { return nil }
            let variants: [String] = (row["variants"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
                ?? (row["variants"] as? [String: Any]).map { Array($0.keys).sorted(by: variantOrder) } ?? []
            let costs = row["cost"] as? [[String: Any]] ?? []
            let base = costs.first { $0["tier"] == nil } ?? (row["cost"] as? [String: Any])
            return OpenCodeCatalogModel(providerID: providerID, modelID: modelID, name: row["name"] as? String ?? modelID,
                                        providerName: names[providerID], variants: variants,
                                        contextWindow: contextWindow(row["limit"]),
                                        inputPrice: number(base?["input"]), outputPrice: number(base?["output"]),
                                        deprecated: (row["status"] as? String) == "deprecated")
        }
    }

    /// The menu's models: deprecated ones left out, each variant a reasoning effort.
    static func descriptors(_ models: [OpenCodeCatalogModel], defaultModel: String?) -> [AgentModelDescriptor] {
        var seen = Set<String>()
        return models.compactMap { model in
            guard !model.deprecated, seen.insert(model.id).inserted else { return nil }
            var variantSeen = Set<String>()
            let efforts = model.variants.filter { $0 != "default" && variantSeen.insert($0).inserted }
                .map(AgentReasoningEffort.init(rawValue:)).filter { (try? $0.validate()) != nil }
            let title = model.providerName.map { "\(model.name) · \($0)" } ?? model.name
            let descriptor = AgentModelDescriptor(id: model.id, title: String(title.prefix(512)), reasoningEfforts: Array(efforts.prefix(32)),
                                                  defaultReasoningEffort: model.defaultVariant.flatMap {
                                                      $0 == "default" ? nil : AgentReasoningEffort(rawValue: $0) },
                                                  isDefault: model.id == defaultModel)
            return (try? AgentModelCatalogReply(models: [descriptor]).validate()) == nil ? nil : descriptor
        }
    }

    /// Splits `provider/model`; nil without both halves.
    static func split(_ id: String?) -> (providerID: String, modelID: String)? {
        guard let id = id?.trimmingCharacters(in: .whitespaces), let slash = id.firstIndex(of: "/"),
              slash != id.startIndex, id.index(after: slash) != id.endIndex else { return nil }
        return (String(id[..<slash]), String(id[id.index(after: slash)...]))
    }

    /// Reads the catalog from a server of either generation.
    static func read(_ client: OpenCodeHTTPClient, directory: String?) async throws -> [AgentModelDescriptor] {
        let location = client.location(directory)
        switch client.generation {
        case .v1:
            let reply = try await client.json("GET", "/provider", query: location)
            let parsed = parseV1(reply)
            return descriptors(parsed.models, defaultModel: parsed.defaultModel)
        case .v2:
            async let models = client.json("GET", "/api/model", query: location)
            // Provider names only decorate the titles; a slow or failed read leaves them out.
            async let providers = try? client.json("GET", "/api/provider", query: location, timeout: 3)
            return descriptors(parseV2(models: try await models, providers: await providers), defaultModel: nil)
        }
    }

    /// The context window of one model, read through the catalog. Nil when it can't be read.
    static func contextWindow(_ client: OpenCodeHTTPClient, model: String, directory: String?) async -> Int? {
        guard let (providerID, modelID) = split(model) else { return nil }
        let location = client.location(directory)
        switch client.generation {
        case .v1:
            guard let reply = try? await client.json("GET", "/provider", query: location, timeout: 10) else { return nil }
            return parseV1(reply).models.first { $0.providerID == providerID && $0.modelID == modelID }?.contextWindow
        case .v2:
            guard let reply = try? await client.json("GET", "/api/model", query: location, timeout: 10) else { return nil }
            return parseV2(models: reply, providers: nil).first { $0.providerID == providerID && $0.modelID == modelID }?.contextWindow
        }
    }

    private static func contextWindow(_ value: Any?) -> Int? {
        guard let limit = value as? [String: Any] else { return nil }
        for key in ["input", "context"] {
            if let tokens = (limit[key] as? NSNumber)?.intValue, tokens > 0 { return tokens }
        }
        return nil
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue.isFinite ? number.doubleValue : nil
    }

    /// Variants in the usual order of levels, others after them by name.
    static func variantOrder(_ a: String, _ b: String) -> Bool {
        let levels = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
        switch (levels.firstIndex(of: a), levels.firstIndex(of: b)) {
        case let (x?, y?): return x < y
        case (.some, nil): return true
        case (nil, .some): return false
        case (nil, nil): return a < b
        }
    }
}
