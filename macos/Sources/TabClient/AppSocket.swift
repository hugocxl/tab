import Darwin
import Foundation
import TabCore
import TabProtocol

/// Any JSON value, for browser command arguments and results.
public enum JSONValue: Hashable, Sendable, Codable, CustomStringConvertible {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(UInt64.self) {
            self = .uint(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .uint(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    public var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// Compact JSON, keys sorted.
    public var description: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}

/// A request to the desktop app over `app.sock`: one JSON request, after which
/// the client closes its writing side, and one JSON reply, after which the app
/// closes the connection.
///
///     {"type":"open","path":"/Users/me/code/app"}
///     {"type":"show","pane":{"kind":"agent","session":"…","repository":"…","beside":"…"}}
///     {"type":"pane","control":{"action":"close","pane":"right","caller":"…"}}
///     {"verb":"browser.click","args":{"tabId":"…","selector":"#go"}}
public enum AppRequest: Hashable, Sendable, Codable {
    /// Opens a folder as a repository, selecting it if it is one already.
    case open(path: String)
    /// A browser automation command; see `BrowserCommand` for the names and
    /// their arguments.
    case browser(command: String, args: [String: JSONValue])
    /// Shows a running terminal or agent conversation in a pane, focusing it.
    case show(AppPane)
    /// Opens a simulator, editor or diff pane.
    case add(AppNewPane)
    /// Lists the panes the app shows, or focuses, closes, zooms, moves or
    /// resizes one.
    case pane(AppPaneControl)
    /// Lists this Mac and every configured remote host with live connection state.
    case hosts
    /// A request from a newer `tab`; answer with an error.
    case unknown(String)

    private enum Keys: String, CodingKey { case verb, args, type, path, pane, control }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        if let verb = try container.decodeIfPresent(String.self, forKey: .verb) {
            let args = container.contains(.args)
                ? try container.decode([String: JSONValue].self, forKey: .args) : [:]
            guard verb.hasPrefix("browser.") else {
                self = .unknown(verb)
                return
            }
            let command = String(verb.dropFirst("browser.".count))
            self = .browser(command: command == "eval" ? "evaluate" : command, args: args)
            return
        }
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "open": self = .open(path: try container.decode(String.self, forKey: .path))
        case "show": self = .show(try container.decode(AppPane.self, forKey: .pane))
        case "add": self = .add(try container.decode(AppNewPane.self, forKey: .pane))
        case "pane":
            // An action from a newer `tab` is unknown, not an invalid request.
            guard let control = try? container.decode(AppPaneControl.self, forKey: .control) else {
                self = .unknown("pane")
                return
            }
            self = .pane(control)
        case "hosts": self = .hosts
        default: self = .unknown(type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .open(let path):
            try container.encode("open", forKey: .type)
            try container.encode(path, forKey: .path)
        case .browser(let command, let args):
            let verb = command == "evaluate" ? "eval" : command
            try container.encode("browser.\(verb)", forKey: .verb)
            try container.encode(args, forKey: .args)
        case .show(let pane):
            try container.encode("show", forKey: .type)
            try container.encode(pane, forKey: .pane)
        case .add(let pane):
            try container.encode("add", forKey: .type)
            try container.encode(pane, forKey: .pane)
        case .pane(let control):
            try container.encode("pane", forKey: .type)
            try container.encode(control, forKey: .control)
        case .hosts:
            try container.encode("hosts", forKey: .type)
        case .unknown(let type):
            try container.encode(type, forKey: .verb)
        }
    }
}

/// A pane without a session for the app to open: a simulator, an editor or a
/// diff. An editor or diff already showing its file is focused. Otherwise, as
/// a pane, it opens on the `edge` of the pane `anchor` names, else of the pane
/// showing `beside`, else in `repository`; as a tab, it opens as a new tab of the
/// Home `repository`.
public struct AppNewPane: Hashable, Sendable, Codable {
    public enum Content: Hashable, Sendable, Codable {
        /// A simulator or emulator; one not chosen shows the simulator picker.
        case simulator(SimulatorPane)
        /// A file, absolute or relative to the repository, at a 1-based `line`.
        case editor(path: String, line: Int?)
        /// A file's working tree changes, or its staged ones.
        case diff(path: String, staged: Bool)
    }

    public var content: Content
    public var repository: RepositoryId
    public var beside: SessionId?
    public var placement: AppPane.Placement
    /// Which side of its neighbor the pane opens on; chosen from content when missing.
    public var edge: Direction?
    /// The pane to open beside instead of `beside`'s, as `tab pane` names one.
    public var anchor: String?
    /// Requested share of the tab (15 to 85 percent) along the split axis.
    public var share: Int?
    /// Dock along the whole tab edge rather than splitting only the anchor pane.
    public var dock: Bool?

    public init(content: Content, repository: RepositoryId, beside: SessionId? = nil,
                placement: AppPane.Placement = .pane, edge: Direction? = nil, anchor: String? = nil,
                share: Int? = nil, dock: Bool? = nil) {
        self.content = content
        self.repository = repository
        self.beside = beside
        self.placement = placement
        self.edge = edge
        self.anchor = anchor
        self.share = share
        self.dock = dock
    }
}

/// A terminal or agent conversation for the app to show. A pane already
/// showing it is focused. Otherwise, as a pane, it opens on the `edge` of the
/// pane `anchor` names, else of the pane showing `beside`, such as the agent
/// or terminal that asked, else in `repository`; as a tab, it opens as a new tab
/// of the Home `repository`.
public struct AppPane: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case terminal, agent
    }

    /// Where a new pane goes: into an existing tab, or a new tab in Home.
    public enum Placement: String, Hashable, Sendable, Codable {
        case pane, tab
    }

    public var kind: Kind
    public var session: SessionId
    public var repository: RepositoryId
    /// An agent's provider; Claude Code when missing.
    public var provider: AgentChatProvider?
    public var beside: SessionId?
    public var placement: Placement
    /// Which side of its neighbor the pane opens on; chosen from content when missing.
    public var edge: Direction?
    /// The pane to open beside instead of `beside`'s, as `tab pane` names one.
    public var anchor: String?
    /// Requested share of the tab (15 to 85 percent) along the split axis.
    public var share: Int?
    /// Dock along the whole tab edge rather than splitting only the anchor pane.
    public var dock: Bool?

    public init(kind: Kind, session: SessionId, repository: RepositoryId, provider: AgentChatProvider? = nil,
                beside: SessionId? = nil, placement: Placement = .pane, edge: Direction? = nil,
                anchor: String? = nil, share: Int? = nil, dock: Bool? = nil) {
        self.kind = kind
        self.session = session
        self.repository = repository
        self.provider = provider
        self.beside = beside
        self.placement = placement
        self.edge = edge
        self.anchor = anchor
        self.share = share
        self.dock = dock
    }

    private enum Keys: String, CodingKey {
        case kind, session, provider, beside, placement, edge, anchor, repository, share, dock
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        kind = try container.decode(Kind.self, forKey: .kind)
        session = try container.decode(SessionId.self, forKey: .session)
        repository = try container.decode(RepositoryId.self, forKey: .repository)
        provider = try container.decodeIfPresent(AgentChatProvider.self, forKey: .provider)
        beside = try container.decodeIfPresent(SessionId.self, forKey: .beside)
        placement = try container.decodeIfPresent(Placement.self, forKey: .placement) ?? .pane
        edge = try container.decodeIfPresent(Direction.self, forKey: .edge)
        anchor = try container.decodeIfPresent(String.self, forKey: .anchor)
        share = try container.decodeIfPresent(Int.self, forKey: .share)
        dock = try container.decodeIfPresent(Bool.self, forKey: .dock)
    }
}

/// A `tab pane` command for panes the app already shows. Panes are named as
/// `PaneSelector` reads them, by the app, against the pane showing `caller`.
///
///     {"action":"list","all":true}
///     {"action":"move","pane":"…","other":"left","edge":"down","caller":"…"}
public struct AppPaneControl: Hashable, Sendable, Codable {
    public enum Action: String, Hashable, Sendable, Codable, CaseIterable {
        /// The panes of the caller's tab, or with `all` of every tab, as
        /// `{"tabs":[{…,"panes":[…]}]}`.
        case list
        case focus
        /// Closes the pane after its content agrees, as Close Pane does. The
        /// caller's own pane closes just after the reply.
        case close
        /// Shows the pane alone in its tab, or with `zoomed` false the whole tab again.
        case zoom
        /// Docks the pane on `edge` of `other`, by default the caller's pane.
        case move
        /// Docks the pane along a whole tab edge (`edge`) with `percent` share.
        case position
        /// Exchanges the places of the pane and `other`.
        case swap
        /// Gives the pane `percent` of its tab's width or height (`axis`).
        case resize
        /// Gives every row and column of the pane's tab equal shares.
        case equalize
        /// Closes a tab as Close Tab does: `pane` names the tab by its ID or by
        /// one of its panes. A worktree's tab removes the worktree, which the
        /// app refuses without `force` when anything would be lost, since the
        /// user may be at another computer and never see its question.
        case closeTab
    }

    public var action: Action
    /// The pane acted on; `nil` means the caller's.
    public var pane: String?
    /// The other pane of `move` and `swap`.
    public var other: String?
    public var edge: Direction?
    /// The share of the tab `resize` gives the pane, 1 to 100.
    public var percent: Int?
    /// `horizontal` resizes the width, `vertical` the height.
    public var axis: Axis?
    /// `list`: every tab instead of the caller's.
    public var all: Bool?
    /// `zoom`: false shows the whole tab again.
    public var zoomed: Bool?
    /// `closeTab`: closes a worktree's tab even when that loses work, which
    /// the user agreed to where the command came from.
    public var force: Bool?
    /// The Tab terminal or agent the command runs in.
    public var caller: SessionId?
    /// `list`: limit tabs to the server this host name, ID or SSH alias names.
    public var host: String?

    public init(_ action: Action, pane: String? = nil, other: String? = nil, edge: Direction? = nil,
                percent: Int? = nil, axis: Axis? = nil, all: Bool? = nil, zoomed: Bool? = nil,
                force: Bool? = nil, caller: SessionId? = nil, host: String? = nil) {
        self.action = action
        self.pane = pane
        self.other = other
        self.edge = edge
        self.percent = percent
        self.axis = axis
        self.all = all
        self.zoomed = zoomed
        self.force = force
        self.caller = caller
        self.host = host
    }
}

/// The app's answer:

///
///     {"ok":true,"value":…}
///     {"ok":false,"error":"No tab with that ID"}
public enum AppReply: Hashable, Sendable, Codable {
    case ok(JSONValue)
    case failed(String)

    private enum Keys: String, CodingKey { case ok, value, error }

    public init(from decoder: Decoder) throws {
        let reply = try JSONValue(from: decoder)
        if reply["ok"] == .bool(true) {
            self = .ok(reply["value"] ?? .null)
            return
        }
        self = .failed(reply["error"]?.string ?? "Tab did not handle the request")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .ok(let result):
            try container.encode(true, forKey: .ok)
            try container.encode(result, forKey: .value)
        case .failed(let error):
            try container.encode(false, forKey: .ok)
            try container.encode(error, forKey: .error)
        }
    }
}

public enum AppSocketError: Error, Hashable, Sendable, CustomStringConvertible {
    /// Nothing listens: the app isn't running.
    case notRunning
    case noResponse
    case transport(String)
    /// The app answered with an error.
    case failed(String)

    public var description: String {
        switch self {
        case .notRunning: "the Tab desktop app is not running"
        case .noResponse: "no response from Tab"
        case .transport(let message): "could not reach Tab: \(message)"
        case .failed(let message): message
        }
    }
}

extension AppSocketError: LocalizedError {
    public var errorDescription: String? { description }
}

/// Both sides of `app.sock`.
public enum AppSocket {
    public static let maxRequestBytes = 8 * 1024 * 1024
    public static let maxReplyBytes = 128 * 1024 * 1024

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    /// Sends `request` with a read/write timeout; an error reply
    /// throws `failed`. Each successful I/O operation renews the timeout.
    public static func call(socket: URL, _ request: AppRequest, timeout: TimeInterval) throws -> JSONValue {
        let stream: FileDescriptorStream
        do {
            stream = try FileDescriptorStream.connect(unixSocket: socket.path)
        } catch let error as TransportError where LocalServer.unavailable(error) {
            throw AppSocketError.notRunning
        } catch {
            if let transport = error as? TransportError, case .system(_, let code) = transport {
                throw ioError(code)
            }
            throw AppSocketError.transport(String(describing: error))
        }
        defer { stream.close() }
        guard timeout > 0, timeout.isFinite else { throw ioError(EINVAL) }
        let seconds = min(timeout, Double(Int.max / 2))
        var interval = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - seconds.rounded(.down)) * 1_000_000))
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            guard setsockopt(stream.readDescriptor, SOL_SOCKET, option, &interval,
                             socklen_t(MemoryLayout<timeval>.size)) == 0 else { throw ioError(errno) }
        }
        let requestData = try encode(request)
        try requestData.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = send(stream.writeDescriptor, base + offset, bytes.count - offset, MSG_NOSIGNAL)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ioError(errno)
                }
                offset += count
            }
        }
        guard shutdown(stream.writeDescriptor, SHUT_WR) == 0 else { throw ioError(errno) }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count < maxReplyBytes {
            let count = chunk.withUnsafeMutableBytes { bytes in
                recv(stream.readDescriptor, bytes.baseAddress, min(bytes.count, maxReplyBytes - data.count), 0)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw ioError(errno)
            }
            data.append(contentsOf: chunk[..<count])
        }
        if data.isEmpty { throw AppSocketError.noResponse }
        guard let reply = try? JSONDecoder().decode(AppReply.self, from: data) else {
            throw AppSocketError.failed("invalid reply from Tab")
        }
        switch reply {
        case .ok(let result): return result
        case .failed(let error): throw AppSocketError.failed(error)
        }
    }

    private static func ioError(_ code: Int32) -> AppSocketError {
        if code == EAGAIN || code == EWOULDBLOCK { return .noResponse }
        return .transport("\(String(cString: strerror(code))) (os error \(code))")
    }

    static func readAll(_ stream: ByteStream, limit: Int) throws -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count <= limit {
            let count = try chunk.withUnsafeMutableBytes { try stream.read(into: $0) }
            guard count > 0 else { return data }
            data.append(contentsOf: chunk[0 ..< count])
        }
        throw AppSocketError.transport("the message is too large")
    }
}

/// The app's side of `app.sock`: accepts connections on a background thread
/// and answers each request with `handler`. Only this user can open the socket.
public final class AppSocketServer: @unchecked Sendable {
    public typealias Handler = @Sendable (AppRequest) async -> AppReply
    /// A handler told who connected, as the kernel reports it.
    public typealias PeerHandler = @Sendable (AppRequest, AppSocketPeer) async -> AppReply

    private let listener: UnixSocketListener
    /// Connections served at once; more are closed at once, so a client that opens
    /// many and never writes can't tie up the app.
    static let maxClients = 32
    /// How long a client may take to send its request or read the reply.
    static let ioTimeout: TimeInterval = 5

    public convenience init(socket: URL, handler: @escaping Handler) throws {
        try self.init(socket: socket, peerHandler: { request, _ in await handler(request) })
    }

    public init(socket: URL, peerHandler handler: @escaping PeerHandler) throws {
        try TabDirs.ownFolder(socket.deletingLastPathComponent())
        listener = try UnixSocketListener(path: socket.path)
        do {
            try TabDirs.ownSocket(socket.path)
        } catch {
            listener.close()
            throw error
        }
        let listener = listener
        let slots = SocketSlots(Self.maxClients)
        let thread = Thread {
            while let client = try? listener.accept() {
                guard slots.take() else {
                    client.close()
                    continue
                }
                SocketSlots.setTimeouts(client, seconds: Self.ioTimeout)
                Task.detached {
                    await Self.serve(client, handler)
                    slots.give()
                }
            }
        }
        thread.name = "TabClient.app-socket"
        thread.start()
    }

    deinit {
        listener.close()
    }

    /// Stops accepting and removes the socket.
    public func close() {
        listener.close()
    }

    private static func serve(_ client: FileDescriptorStream, _ handler: PeerHandler) async {
        // Read before the request: the kernel's answer, not anything the
        // client says about itself.
        let peer = AppSocketPeer(descriptor: client.readDescriptor)
        let request = try? await blocking {
            try SocketSlots.withDeadline(client, seconds: ioTimeout) {
                try AppSocket.readAll(client, limit: AppSocket.maxRequestBytes)
            }
        }
        let reply: AppReply
        if let request, let decoded = try? JSONDecoder().decode(AppRequest.self, from: request) {
            reply = await handler(decoded, peer)
        } else {
            reply = .failed("invalid request")
        }
        if let data = try? AppSocket.encode(reply) {
            _ = try? await blocking { try SocketSlots.withDeadline(client, seconds: ioTimeout) { try client.write(data) } }
        }
        client.close()
    }
}

/// The process on the other end of an `app.sock` connection, from the
/// kernel (`LOCAL_PEERPID`), so the app can check what the caller runs inside
/// instead of trusting the environment variables it reports.
public struct AppSocketPeer: Hashable, Sendable {
    /// `nil` when the kernel could not say.
    public var pid: pid_t?

    public init(pid: pid_t?) {
        self.pid = pid
    }

    /// The peer of a connected Unix socket.
    public init(descriptor: Int32) {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        let ok = getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 && pid > 0
        self.pid = ok ? pid : nil
    }
}

/// The browser automation commands `tab browser` sends as
/// `{"verb":"browser.<command>","args":{…}}` (`evaluate` uses `eval`). Every command but
/// `open` and `list` names its browser with `"tabId"`; without one the app
/// picks the browser of `"caller"` (the terminal or agent's session): the
/// one it last named or opened, else the only one in its tab, else the only
/// one at all. Element commands take a `"selector"`: a CSS selector, or a ref
/// a snapshot printed (`@e3`, or `@f2e5` in a cross-origin frame); they
/// answer `false` when no element matches a CSS selector, and fail for a ref
/// that no longer names one. Actions (click, hover, fill, type, press, select,
/// setChecked, upload, scroll) answer `true`, or an object with `"ok"` and any
/// of `"note"` (how Tab had to do it), `"warning"`, `"dialog"` (one the action
/// opened), `"opened"` (browsers the page opened) and `"diff"` (with
/// `"settle": true`, what changed once the page settled).
/// Waits take an optional `"timeoutMs"` (capped at 60000).
public enum BrowserCommand: String, Hashable, Sendable, CaseIterable {
    /// `url?`, `profile?`, `repository?`, `beside?` (a terminal or agent's session),
    /// `tab` (a new tab in Home), `edge?` (left, right, up, down), `anchor?` (a
    /// pane as `tab pane` names one) → the new browser's ID (string). With
    /// `reuse: true`, the caller's browser loads `url` instead when it has one.
    case open
    /// `repository?`, `worktree?` → `[{"id","title","url","profile","active","current"}]`;
    /// `current` marks the caller's browser.
    case list
    /// `url` → `true`.
    case navigate
    /// → `{"title","url","text"}`.
    case read
    case close
    case reload
    case back
    case forward
    /// `format?` (png, jpeg), `quality?` (1–100), `maxWidth?`, `full?`,
    /// `selector?`, `annotate?` → `{"png": base64}` for PNGs, else `{"image": base64, "format"}`;
    /// annotated ones add `"refs"`, the labeled refs.
    case screenshot
    /// `script` → the script's result.
    case evaluate
    case click
    case hover
    case scrollIntoView
    /// `selector`, `checked`.
    case setChecked
    /// `selector`, `text`.
    case fill
    /// `selector`, `text`, `submit`.
    case type
    /// `key`, `selector?`.
    case press
    /// `selector`, `value`.
    case select
    /// `selector`, `files` (absolute paths).
    case upload
    /// `selector?`, `x`, `y` (CSS pixels) → `true`.
    case scroll
    /// The user's unsent notes on the page → `{"text", "notes"}`: `text` as an
    /// agent gets it, and each note with its `element` or `picture`.
    case annotations
    /// `property` (visible, hidden, enabled, disabled, checked), `selector` → Bool.
    case `is`
    case getText
    case getValue
    case getCount
    /// `selector`, `attribute`.
    case getAttribute
    /// `selector?`.
    case getHTML
    /// `selector` → `{"x","y","width","height"}` in the page's viewport, CSS pixels.
    case getBox
    /// `kind` (role, text, label, placeholder, testid), `value`.
    case find
    /// `selector?` → interactive elements, each with a `selector` and `ref`.
    /// With `refs: true` → `{"text", "nodes", "truncated"}`: one line per
    /// element (`@e1 [button] "Send"`), filtered by `interactive?`,
    /// `compact?`, `depth?` and `urls?`; with `delta: true`, `text` is the
    /// change since the last snapshot.
    case snapshot
    /// `selector?`, `text?`, `urlContains?`, `function?`, `load?` (load,
    /// networkidle), `timeoutMs?`: all that are given must hold.
    case wait
    /// `selector`, `timeoutMs?`.
    case waitFor
    /// `timeoutMs?`.
    case waitForNavigation
    /// `key`, `kind` (local, session).
    case storageGet = "storage.get"
    /// `key`, `value`, `kind`.
    case storageSet = "storage.set"
    /// `kind`.
    case storageClear = "storage.clear"
    /// `url?`.
    case cookiesGet = "cookies.get"
    /// `name`, `value`, `domain`, `path?`, `secure?`, `httpOnly?`, `expires?` (Unix seconds).
    case cookiesSet = "cookies.set"
    /// `name`, `domain?`.
    case cookiesDelete = "cookies.delete"
    case cookiesClear = "cookies.clear"
    /// `action?` (status, accept, dismiss), `text?` → the open dialog
    /// (`{"type","message","origin","defaultText"?}`) or `null`.
    case dialog
    /// `clear?` → `[{"level","text","url","time"}]`.
    case console
    /// `clear?` → `[{"text","source","line","column","stack","time"}]`.
    case errors
    /// `filter?`, `method?`, `status?` (`404`, `4xx`), `type?` (fetch, xhr),
    /// `clear?` → `[{"id","method","url","type","status"?,"error"?,"ms"?,"pending","time"}]`;
    /// with `id`, that request with its headers and bodies.
    case network
    /// `clear?` → `[{"id","url","path"?,"state","error"?,"time"}]`; `state` is
    /// downloading, done or failed.
    case downloads
    /// `timeoutMs?` → the next download once it finishes, or `null`.
    case waitForDownload
    /// → `{"version","url","cookies","origins":[{"origin","localStorage"}]}`.
    case stateSave = "state.save"
    /// `state` (what `state.save` gave) → `{"cookies","localStorage","skipped"}`.
    case stateLoad = "state.load"
    /// `width`, `height`, or `reset: true`.
    case setViewport = "set.viewport"
    /// `device` (iphone, ipad, pixel, desktop) → `{"width","height","reloaded"}`.
    case setDevice = "set.device"
    /// `media` (dark, light, auto).
    case setMedia = "set.media"

    /// How long a wait may take by default, and at most.
    public static let defaultWait: TimeInterval = 5
    public static let defaultNavigationWait: TimeInterval = 10
    public static let maxWait: TimeInterval = 60
}

/// How many accepted connections a socket serves at once, and their I/O timeouts.
final class SocketSlots: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var used = 0

    init(_ limit: Int) {
        self.limit = limit
    }

    /// Takes a place; false when every place is taken.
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

    /// Runs `work`, closing `stream` if it takes longer than `seconds`, which wakes
    /// a read or write blocked on it. `FileDescriptorStream` waits with `poll`, which
    /// socket timeouts don't bound, so this is what ends a client that stalls.
    static func withDeadline<T>(_ stream: FileDescriptorStream, seconds: TimeInterval,
                                _ work: () throws -> T) rethrows -> T {
        let state = Deadline()
        // Weak: the stream's descriptor closes when it is freed, which must not wait for the timer.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { [weak stream] in
            if state.expire() { stream?.close() }
        }
        defer { state.finish() }
        return try work()
    }

    private final class Deadline: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        /// True when the work was still running, which now counts as timed out.
        func expire() -> Bool {
            lock.withLock {
                defer { done = true }
                return !done
            }
        }

        func finish() {
            lock.withLock { done = true }
        }
    }

    /// A read or write that waits longer than `seconds` fails instead of blocking.
    static func setTimeouts(_ stream: FileDescriptorStream, seconds: TimeInterval) {
        var time = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - seconds.rounded(.down)) * 1_000_000))
        let size = socklen_t(MemoryLayout<timeval>.size)
        for descriptor in Set([stream.readDescriptor, stream.writeDescriptor]) {
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &time, size)
            setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &time, size)
        }
    }
}
