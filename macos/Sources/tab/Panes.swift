import Foundation
import TabClient
import TabCore
import TabProtocol

/// `pane new` and `tab new`: terminals, agents, browsers, simulators, editors
/// and diffs shown in the app on this computer.
enum Panes {
    static func run(_ pane: CLIPane, json: Bool) async throws {
        guard !App.overSSH else { throw CLIError("panes open in the app on this Mac, not over SSH") }
        if !pane.compare.isEmpty, case .agent(_, let message) = pane.content, let base = pane.start.worktree {
            // The same agent once per provider, each in a worktree of its own.
            for provider in pane.compare {
                var one = pane
                one.compare = []
                one.content = .agent(provider: provider, message: message)
                one.start.worktree = "\(base)-\(provider)"
                do {
                    try await run(one, json: json)
                } catch {
                    throw CLIError("\(provider): \(CLI.message(error))")
                }
            }
            return
        }
        if case .browser(let url, let profile) = pane.content {
            try await refuseProjectBrowser(pane)
            let environment = ProcessInfo.processInfo.environment
            let caller = (environment["TAB_AGENT_ID"] ?? environment["TAB_SESSION_ID"]).flatMap(SessionId.init(string:))
            var invocation = BrowserInvocation.open(url: url, profile: profile, repository: pane.repository,
                                                    beside: pane.placement == .pane ? caller : nil,
                                                    placement: pane.placement, edge: pane.edge, anchor: pane.beside)
            if json { invocation.output = .idJSON }
            return try BrowserCommandRunner.run(invocation)
        }
        let target = Target(host: nil)
        let client = try await target.connect(start: true)
        defer { client.close() }
        let caller = pane.placement == .pane ? caller(server: client.server.server) : nil
        if let content = try await content(pane, client: client) {
            let repository = try await repository(pane, client: client, target: target)
            try refuseProject(repository)
            let request = AppNewPane(content: try file(content, in: repository), repository: repository.id, beside: caller,
                                     placement: pane.placement, edge: pane.edge, anchor: pane.beside)
            do {
                _ = try App.call(.add(request), timeout: try App.replyTime(), startApp: true)
            } catch {
                throw CLIError("could not open the pane: \(CLI.message(error))")
            }
            return Output.ok(json: json)
        }
        let shown: AppPane
        let record: JSONValue
        var started: AgentChatSnapshot?
        var message: String?
        var providerID: String?
        switch pane.content {
        case .terminal(let selector?, _, _):
            if pane.placement == .pane { try refuseProject(try await repository(pane, client: client, target: target)) }
            let session = try await Sessions.calling(selector, client: client)
            guard let info = try await client.sessions().first(where: { $0.id == session }) else {
                throw CLIError("session \(session) isn't running")
            }
            shown = AppPane(kind: .terminal, session: session, repository: info.repository, beside: caller,
                            placement: pane.placement, edge: pane.edge, anchor: pane.beside)
            record = Sessions.record(info)
        case .terminal(nil, let directory, let command):
            let repository = try await repository(pane, client: client, target: target)
            try refuseProject(repository)
            let session = try await Sessions.start(in: repository, directory: directory, command: command, client: client,
                                                   target: target)
            shown = AppPane(kind: .terminal, session: session.id, repository: session.repository, beside: caller,
                            placement: pane.placement, edge: pane.edge, anchor: pane.beside)
            record = Sessions.record(session)
        case .agent(let name, let text):
            try checkStart(pane.start, client: client)
            if let thread = try await thread(pane, provider: name, message: text, client: client, target: target) {
                return Output.record(agentRecord(thread), columns: ["id"], json: json)
            }
            // Before the worktree, so a provider that can't start leaves none behind.
            let (provider, id) = try await Agents.provider(name, sending: text != nil, model: pane.start.model,
                                                           client: client)
            let repository = try await agentRepository(pane, client: client, target: target)
            providerID = id
            let snapshot = try await client.agentChat(.create(session: SessionId(), repository: repository, provider: provider,
                                                              options: pane.start.options))
            shown = AppPane(kind: .agent, session: snapshot.session, repository: snapshot.repository,
                            provider: snapshot.provider, beside: caller, placement: pane.placement,
                            edge: pane.edge, anchor: pane.beside)
            record = agentRecord(snapshot)
            started = snapshot
            message = text
        case .fork(let agent, let selector, let text):
            guard let source = agent.flatMap(SessionId.init(string:)) ?? Agents.hostingAgent(server: client.server.server)
            else { throw CLIError("give an agent ID; this isn't a Tab agent on that server") }
            try checkStart(pane.start, client: client)
            if pane.placement == .pane, pane.start.worktree == nil {
                try refuseProject(try await repository(pane, client: client, target: target))
            }
            var repository: RepositoryId?
            if pane.start.worktree != nil {
                repository = try await agentRepository(pane, client: client, target: target)
            } else if let selector {
                repository = try await Repositories.resolve(selector, client: client, target: target).id
            }
            var snapshot = try await client.agentChat(.fork(session: SessionId(), from: source, repository: repository))
            if let repository, snapshot.repository != repository {
                // A server older than forking into another repository forked in place.
                _ = try? await client.agentChat(.close(session: snapshot.session))
                throw CLIError("the server can't fork into another repository; update Tab")
            }
            if let access = pane.start.access, access != snapshot.accessMode {
                do {
                    snapshot = try await client.agentChat(.setAccess(session: snapshot.session, mode: access))
                } catch {
                    _ = try? await client.agentChat(.close(session: snapshot.session))
                    throw CLIError("could not give the fork \(access.title): \(CLI.message(error))")
                }
            }
            shown = AppPane(kind: .agent, session: snapshot.session, repository: snapshot.repository,
                            provider: snapshot.provider, beside: caller, placement: pane.placement,
                            edge: pane.edge, anchor: pane.beside)
            record = agentRecord(snapshot)
            started = snapshot
            message = text
        case .browser, .simulator, .editor, .diff:
            return
        }
        do {
            _ = try App.call(.show(shown), timeout: try App.replyTime(), startApp: true)
        } catch {
            throw CLIError("started \(shown.session), but could not show it: \(CLI.message(error))")
        }
        if let started, let message {
            do {
                _ = try await client.agentChat(.send(session: started.session, text: message, model: started.model,
                                                     reasoningEffort: started.reasoningEffort,
                                                     provider: providerID == nil ? nil : started.provider, providerID: providerID))
            } catch {
                throw CLIError("started \(started.session), but could not send it the message: \(CLI.message(error))")
            }
        }
        Output.record(record, columns: ["id"], json: json)
    }

    /// A simulator, editor or diff pane's content, with its simulator found on the
    /// server; `nil` for other panes.
    static func content(_ pane: CLIPane, client: ServerClient) async throws -> AppNewPane.Content? {
        switch pane.content {
        case .simulator(let name):
            let running = try await client.listSimulators().filter(\.booted)
            let chosen = name == nil && running.count != 1 ? nil : try await Simulators.resolve(name, client: client)
            guard let simulator = chosen else { return .simulator(SimulatorPane()) }
            return .simulator(simulator.simulator.platform == .iOS ? SimulatorPane(udid: simulator.simulator.id, name: simulator.name)
                                                          : SimulatorPane(avd: simulator.simulator.id, name: simulator.name))
        case .editor(let path, let line): return .editor(path: path, line: line)
        case .diff(let path, let staged): return .diff(path: path, staged: staged)
        case .terminal, .agent, .fork, .browser: return nil
        }
    }

    /// `content` with its file made absolute, refusing one outside `repository`
    /// or, for an editor, one that isn't a file.
    static func file(_ content: AppNewPane.Content, in repository: RepositoryDescriptor) throws -> AppNewPane.Content {
        let root = repository.directory.rawValue
        func inside(_ path: String) throws -> String {
            let absolute = Paths.absolute(path)
            guard absolute.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
                throw CLIError("\(path) isn't in the repository \(repository.name) (\(root))")
            }
            return absolute
        }
        switch content {
        case .simulator: return content
        case .editor(let path, let line):
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: Paths.absolute(path), isDirectory: &isDirectory),
                  !isDirectory.boolValue else { throw CLIError("\(path) isn't a file") }
            return .editor(path: try inside(path), line: line)
        case .diff(let path, let staged): return .diff(path: try inside(path), staged: staged)
        }
    }

    /// Where a new terminal or agent belongs: Home for a tab; for a pane, the
    /// repository given, else the caller's, else Home.
    static func repository(_ pane: CLIPane, client: ServerClient, target: Target) async throws -> RepositoryDescriptor {
        guard pane.placement == .pane else { return try Sessions.home(try await client.catalog().repositories) }
        return try await Sessions.repository(pane.repository, client: client, target: target)
    }

    /// Refuses a pane in a project, which Tab shows as its conversation and
    /// threads, with no panes to split or open.
    static func refuseProject(_ repository: RepositoryDescriptor) throws {
        guard repository.isProject else { return }
        throw CLIError("\(repository.name) is a project, which has no panes; it runs threads, "
            + "so start one with tab thread new -- \"<task>\"")
    }

    /// `refuseProject` for a browser, which opens without the server: asks it only
    /// when the pane would open in a repository other than Home.
    static func refuseProjectBrowser(_ pane: CLIPane) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard pane.placement == .pane,
              pane.repository != nil || environment["TAB_AGENT_ID"] != nil || environment["TAB_SESSION_ID"] != nil else { return }
        let target = Target(host: nil)
        guard let client = try? await target.connect(start: false) else { return }
        defer { client.close() }
        // A repository the server can't name is the browser's to report.
        guard client.supports(.projects),
              let repository = try? await repository(pane, client: client, target: target) else { return }
        try refuseProject(repository)
    }

    /// In a project, a new agent pane with a message starts a thread there
    /// instead, as `tab thread new` does, and one without a message is refused; nil
    /// elsewhere, or with a worktree, which is a repository of its own.
    static func thread(_ pane: CLIPane, provider: String?, message: String?, client: ServerClient,
                       target: Target) async throws -> AgentChatSnapshot? {
        guard pane.placement == .pane, pane.start.worktree == nil, client.supports(.projects) else { return nil }
        let repository = try await repository(pane, client: client, target: target)
        guard repository.isProject else { return nil }
        guard let message else {
            throw CLIError("\(repository.name) is a project, which has no panes; "
                + "start a thread with tab thread new -- \"<task>\"")
        }
        guard pane.start.access == nil else {
            throw CLIError("\(repository.name) is a project, where a thread gets the coordinator's access; "
                + "leave out --access")
        }
        return try await Threads.create(in: repository, title: nil, prompt: message, provider: provider,
                                        model: pane.start.model, effort: pane.start.effort, client: client)
    }

    static func agentRecord(_ snapshot: AgentChatSnapshot) -> JSONValue {
        .object([
            "id": .string(snapshot.session.description),
            "repositoryId": .string(snapshot.repository.description),
            "provider": .string(snapshot.provider.rawValue),
            "access": .string((snapshot.accessMode ?? .standard).cliName),
            "parent": snapshot.parent.map { .string($0.description) } ?? .null,
        ])
    }

    /// Refuses start options a server that predates them would ignore.
    static func checkStart(_ start: CLIAgentStart, client: ServerClient) throws {
        guard start.options != nil, !client.supports(.agentLineage) else { return }
        throw CLIError("this Tab server can't choose a new agent's model, effort or access; update Tab")
    }

    /// Where a new agent works: a new worktree when `--worktree` names one, of the
    /// repository it would otherwise work in.
    static func agentRepository(_ pane: CLIPane, client: ServerClient, target: Target) async throws -> RepositoryId {
        let repository = try await repository(pane, client: client, target: target)
        guard let name = pane.start.worktree else { return repository.id }
        guard !repository.home else {
            throw CLIError("Home isn't a Git repository; give --repo the repository to make a worktree of")
        }
        return try await Repositories.newWorktree(name, of: repository, client: client, target: target).id
    }

    /// The Tab agent or terminal this command runs in, for a new pane to open beside.
    static func caller(server: ServerId) -> SessionId? {
        Agents.hostingAgent(server: server) ?? Sessions.hostingSession(server: server)
    }
}

/// `pane list`, `focus`, `close`, `zoom`, `move`, `swap`, `resize` and
/// `equalize`: one request to the app, which names panes against the one this
/// command runs in.
enum PaneControl {
    /// How long the user has to answer the app's question before a pane closes.
    static let closeTime: TimeInterval = 120

    static func run(_ control: AppPaneControl, json: Bool) throws {
        guard !App.overSSH else { throw CLIError("panes are in the app on this Mac, not over SSH") }
        var control = control
        let environment = ProcessInfo.processInfo.environment
        control.caller = (environment["TAB_AGENT_ID"] ?? environment["TAB_SESSION_ID"]).flatMap(SessionId.init(string:))
        let reply: JSONValue
        do {
            let extra = [.close, .closeTab].contains(control.action) ? closeTime : 0
            reply = try App.call(.pane(control), timeout: try App.replyTime() + extra, startApp: control.action == .list)
        } catch AppSocketError.failed(let message) where message.hasPrefix("unknown command") {
            let command = control.action == .closeTab ? "tab close" : "pane \(control.action.rawValue)"
            throw CLIError("this Tab app doesn't know tab \(command); update Tab")
        }
        guard control.action == .list else { return Output.ok(json: json) }
        if json { return Output.json(reply) }
        guard case .array(let tabs)? = reply["tabs"] else { throw CLIError("invalid reply from Tab") }
        for tab in tabs {
            guard case .array(let panes)? = tab["panes"] else { continue }
            Output.list(panes, columns: columns, json: false)
        }
    }

    /// The columns `pane list` prints.
    static let columns = ["id", "kind", "position", "flags", "title", "session", "repository"]
}
