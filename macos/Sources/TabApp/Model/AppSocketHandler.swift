import AppKit
import Darwin
import TabClient
import TabCore
import TabProtocol

/// Answers `app.sock`: `tab <folder>`, a second launch handing its folder
/// over, `tab browser`, showing terminals and agents in panes, opening
/// simulator, editor and diff panes, and `tab pane`'s list and changes.

@MainActor
public final class AppSocketHandler {
    unowned let model: AppModel
    private var server: AppSocketServer?
    /// Agent conversations the user let run a sensitive command, by command,
    /// until the app quits.
    private var approved: Set<String> = []

    public init(model: AppModel) {
        self.model = model
    }

    /// Listens on the profile's `app.sock`.
    public func listen() throws {
        guard server == nil else { return }
        let socket = model.dirs.appSocket
        server = try AppSocketServer(socket: socket, peerHandler: { [weak self] request, peer in
            let caller = AppSocketCaller.resolve(pid: peer.pid)
            return await self?.handle(request, caller: caller) ?? .failed("Tab is closing")
        })
    }

    public func close() {
        server?.close()
        server = nil
    }

    /// Browser commands that hand out the user's sign-ins: an agent needs
    /// the user's say-so for them.
    static let sensitiveBrowserCommands: Set<String> = [BrowserCommand.cookiesGet.rawValue, BrowserCommand.stateSave.rawValue]

    /// Answers `request` from `caller`, who the kernel says connected. A
    /// caller inside an agent conversation, or one that could not be checked,
    /// may not read the browser's cookies or saved state without the user
    /// agreeing, nor force a tab closed when that would lose work.
    public func handle(_ request: AppRequest, caller: AppSocketCaller = .user) async -> AppReply {
        switch request {
        case .open(let path):
            return open(path)
        case .browser(let command, let args):
            if Self.sensitiveBrowserCommands.contains(command), caller.isRestricted,
               !(await approve(command, caller: caller)) {
                return .failed("The user did not let this agent run browser \(command)")
            }
            do {
                return .ok(try await model.browserAutomation.handle(command: command, args: args))
            } catch {
                return .failed(error.localizedDescription)
            }
        case .show(let pane):
            defer { model.presenter?.bringToFront() }
            if let failure = anchorFailure(pane.anchor, beside: pane.beside, repository: pane.repository) { return failure }
            guard let shown = model.show(pane) else { return .failed("Could not show \(pane.session)") }
            return .ok(.string(shown.description))
        case .add(let pane):
            defer { model.presenter?.bringToFront() }
            if let failure = anchorFailure(pane.anchor, beside: pane.beside, repository: pane.repository) { return failure }
            guard model.add(pane) != nil else { return .failed("Could not open the pane") }
            return .ok(.bool(true))
        case .pane(let control):
            do {
                return .ok(try await model.control(Self.limit(control, for: caller), restricted: caller.isRestricted))
            } catch {
                return .failed(error.localizedDescription)
            }
        case .hosts:
            return .ok(model.hostList())
        case .unknown(let type):
            return .failed("unknown command \(type)")
        }
    }

    /// What `caller` may ask of `control`: an agent cannot force a tab
    /// closed, so the app's own check stands and a worktree's tab that would
    /// lose work stays open.
    nonisolated static func limit(_ control: AppPaneControl, for caller: AppSocketCaller) -> AppPaneControl {
        var control = control
        if control.action == .closeTab, control.force == true, caller.isRestricted { control.force = false }
        return control
    }

    /// Asks the user whether `caller` may run the sensitive `command`,
    /// remembering a yes for that conversation until the app quits.
    private func approve(_ command: String, caller: AppSocketCaller) async -> Bool {
        let key = caller.agentProcess.map { "\($0) \(command)" }
        if let key, approved.contains(key) { return true }
        guard let presenter = model.presenter else { return false }
        let what = command == BrowserCommand.cookiesGet.rawValue
            ? "read the browser’s cookies" : "save the browser’s cookies and site data"
        let who = caller.agentProcess == nil ? "A program Tab could not identify" : "An agent"
        presenter.bringToFront()
        let allowed = await presenter.confirm(
            title: "Let \(who.lowercased()) \(what)?",
            message: "\(who) asked to \(what) with `tab browser`. They hold your sign-ins to the sites you opened.",
            confirm: "Allow", destructive: true)
        if allowed, let key { approved.insert(key) }
        return allowed
    }

    /// Why a new pane can't open beside the pane `anchor` names; `nil` when
    /// it can, or when no pane is named.
    private func anchorFailure(_ anchor: String?, beside: SessionId?, repository: RepositoryId) -> AppReply? {
        guard anchor != nil, let target = model.state.repository(repository) else { return nil }
        do {
            _ = try model.newPaneAnchor(anchor, beside: beside, in: target)
            return nil
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Selects the folder's repository, adding it first when it isn't one, and
    /// brings the window forward. An empty path only brings the window.
    func open(_ path: String) -> AppReply {
        defer { model.presenter?.bringToFront() }
        guard !path.isEmpty else { return .ok(.bool(true)) }
        let resolved = URL(fileURLWithPath: TabDirs.expandHome(path)).standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failed("\(path) is not a folder")
        }
        guard model.addRepository(resolved) != nil else { return .failed("Could not open \(path)") }
        return .ok(.bool(true))
    }
}

/// Who sent an `app.sock` request, from the kernel's process tree rather
/// than anything the caller reports. `tabd` starts every terminal and agent:
/// a terminal's process gets a pseudo-terminal, an agent conversation's runs
/// on pipes. So a caller whose session process (the child of the outermost
/// `tabd` above it) has no controlling terminal runs inside an agent, however
/// it changed its own environment or terminal. A caller outside `tabd` with a
/// terminal is the user's shell in another app; one with neither could be
/// anything, such as a process an agent left behind, and counts as unverified.
public struct AppSocketCaller: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// A Tab terminal, or a terminal in another app.
        case user
        /// Inside an agent conversation whose process is `pid`.
        case agent(pid_t)
        /// The kernel could not say, or the caller runs without a terminal
        /// outside Tab.
        case unverified
    }

    public var kind: Kind

    public init(_ kind: Kind) {
        self.kind = kind
    }

    public static let user = AppSocketCaller(.user)

    /// Runs inside an agent conversation, or could not be checked.
    public var isRestricted: Bool { kind != .user }

    /// What a remembered approval is keyed by: the agent's process.
    var agentProcess: pid_t? {
        if case .agent(let pid) = kind { return pid }
        return nil
    }

    static let maxDepth = 256

    /// One process as the walk needs it.
    struct Process: Hashable {
        var parent: pid_t
        var name: String
        var hasTerminal: Bool
    }

    /// The caller with process `pid`.
    public static func resolve(pid: pid_t?) -> AppSocketCaller {
        resolve(pid: pid, process: ProcessTree.process(_:))
    }

    static func resolve(pid: pid_t?, process: (pid_t) -> Process?) -> AppSocketCaller {
        guard let pid, pid > 1, let caller = process(pid) else { return AppSocketCaller(.unverified) }
        // The chain from the caller up to launchd.
        var chain: [(pid: pid_t, process: Process)] = [(pid, caller)]
        while let last = chain.last, last.process.parent > 1, chain.count < maxDepth {
            guard let parent = process(last.process.parent) else { return AppSocketCaller(.unverified) }
            chain.append((last.process.parent, parent))
        }
        guard chain.count < maxDepth else { return AppSocketCaller(.unverified) }
        // The outermost tabd: one an agent started itself would sit below the real one.
        if let server = chain.lastIndex(where: { $0.process.name == Executable.server }) {
            guard server > 0 else { return AppSocketCaller(.user) } // tabd itself
            let session = chain[server - 1]
            return AppSocketCaller(session.process.hasTerminal ? .user : .agent(session.pid))
        }
        return AppSocketCaller(caller.hasTerminal ? .user : .unverified)
    }
}

/// Reads other processes from the kernel.
enum ProcessTree {
    static func process(_ pid: pid_t) -> AppSocketCaller.Process? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        let name: String
        if length > 0 {
            name = URL(fileURLWithPath: String(decoding: path[..<Int(length)].map { UInt8(bitPattern: $0) }, as: UTF8.self))
                .lastPathComponent
        } else {
            name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        let terminal = info.kp_proc.p_flag & P_CONTROLT != 0 && info.kp_eproc.e_tdev != -1
        return AppSocketCaller.Process(parent: info.kp_eproc.e_ppid, name: name, hasTerminal: terminal)
    }
}

/// One app per profile: a second launch hands its folder to the running app
/// over `app.sock` and exits.
public enum SingleInstance {
    /// Takes the profile lock, or hands the launch to its owner. A missing
    /// answer is an error, never permission to start another app.
    public static func claim(folder: String?, dirs: TabDirs, patience: TimeInterval = 2) throws -> ProfileLock? {
        try FileManager.default.createDirectory(at: dirs.root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let descriptor = Darwin.open(dirs.root.appendingPathComponent("app.lock").path,
                                     O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return ProfileLock(descriptor: descriptor) }
        let code = errno
        Darwin.close(descriptor)
        guard code == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        _ = try handOver(folder: folder, dirs: dirs, patience: patience)
        return nil
    }

    /// Hands `folder` (or nothing, to bring the window forward) to an app
    /// already running in `dirs`, allowing its socket time to start.
    public static func handOver(folder: String?, dirs: TabDirs, patience: TimeInterval = 2) throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, patience)
        while true {
            do {
                let answer = try AppSocket.call(socket: dirs.appSocket, .open(path: folder ?? ""), timeout: max(0.001, patience))
                guard answer == .bool(true) else { throw ModelError("unexpected reply") }
                return true
            } catch AppSocketError.notRunning where ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: min(0.02, max(0, deadline - ProcessInfo.processInfo.systemUptime)))
            } catch AppSocketError.failed(let message) where message != "invalid reply from Tab" {
                return true
            } catch {
                throw ModelError("Tab is already running but did not answer: \(error.localizedDescription)")
            }
        }
    }

    /// The folder a launch was asked to open: the first argument that is one.
    public static func folder(in arguments: [String]) -> String? {
        for argument in arguments.dropFirst() where !argument.hasPrefix("-") {
            let path = URL(fileURLWithPath: argument).standardizedFileURL.path
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                return path
            }
        }
        return nil
    }
}

/// Holds an app's profile for its lifetime. The lock file stays in place so
/// later launches always contend for the same inode.
public final class ProfileLock: @unchecked Sendable {
    private let descriptor: Int32

    fileprivate init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        Darwin.close(descriptor)
    }
}
