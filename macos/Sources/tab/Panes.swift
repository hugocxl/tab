import Foundation
import TabClient
import TabCore
import TabProtocol

/// `pane new` and `tab new`: terminals, agents, browsers, simulators, editors
/// and diffs shown in the app on this computer.
enum Panes {
    static func run(_ pane: CLIPane, json: Bool) async throws {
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
            if !App.overSSH {
                try await refuseProjectBrowser(pane)
                let environment = ProcessInfo.processInfo.environment
                let caller = (environment["TAB_AGENT_ID"] ?? environment["TAB_SESSION_ID"]).flatMap(SessionId.init(string:))
                var invocation = BrowserInvocation.open(url: url, profile: profile, repository: pane.repository,
                                                        beside: pane.placement == .pane ? caller : nil,
                                                        placement: pane.placement, edge: pane.edge, anchor: pane.beside,
                                                        share: pane.share, dock: pane.dock)
                if json { invocation.output = .idJSON }
                do {
                    return try BrowserCommandRunner.run(invocation, startApp: !App.isRemoteServer)
                } catch AppSocketError.notRunning {
                    // Fall back to tabd's TabStore so headless or remote Tab servers push
                    // the browser pane directly to connected clients.
                }
            }
            let resolvedURL: String?
            if let url {
                guard let resolved = BrowserSettings().resolve(url) else {
                    throw CLIError("invalid url: \(url)")
                }
                resolvedURL = resolved
            } else {
                resolvedURL = nil
            }
            let target = Target(host: nil)
            let client = try await target.connect(start: true)
            defer { client.close() }
            let repository = try await repository(pane, client: client, target: target)
            let caller = pane.placement == .pane ? caller(server: client.server.server) : nil
            let beside = pane.repository != nil && pane.beside == nil ? nil : caller
            let paneId = try await showOnServer(.browser(BrowserPane(url: resolvedURL, profile: profile)),
                                                in: repository, pane: pane, caller: beside, client: client)
            if let paneId {
                return Output.record(.object(["id": .string(paneId.description)]), columns: ["id"], json: json)
            }
            return Output.ok(json: json)
        }
        let target = Target(host: nil)
        let client = try await target.connect(start: true)
        defer { client.close() }
        let caller = pane.placement == .pane ? caller(server: client.server.server) : nil
        if let content = try await content(pane, client: client) {
            let repository = try await repository(pane, client: client, target: target)
            try refuseProject(repository)
            let resolved = try file(content, in: repository)
            let beside = pane.repository != nil && pane.beside == nil ? nil : caller
            if App.overSSH {
                try await showOnServer(paneContent(resolved, in: repository), in: repository, pane: pane,
                                       caller: beside, client: client)
            } else {
                let request = AppNewPane(content: resolved, repository: repository.id, beside: beside,
                                         placement: pane.placement, edge: pane.edge, anchor: pane.beside,
                                         share: pane.share, dock: pane.dock ? true : nil)
                do {
                    _ = try App.call(.add(request), timeout: try App.replyTime(), startApp: !App.isRemoteServer)
                } catch AppSocketError.notRunning {
                    try await showOnServer(paneContent(resolved, in: repository), in: repository, pane: pane,
                                           caller: beside, client: client)
                } catch {
                    throw CLIError("could not open the pane: \(CLI.message(error))")
                }
            }
            return Output.ok(json: json)
        }
        let shown: AppPane
        let record: JSONValue
        var started: AgentChatSnapshot?
        var message: String?
        var providerID: String?
        let beside = pane.repository != nil && pane.beside == nil ? nil : caller
        switch pane.content {
        case .terminal(let selector?, _, _):
            if pane.placement == .pane { try refuseProject(try await repository(pane, client: client, target: target)) }
            let session = try await Sessions.calling(selector, client: client)
            guard let info = try await client.sessions().first(where: { $0.id == session }) else {
                throw CLIError("session \(session) isn't running")
            }
            shown = AppPane(kind: .terminal, session: session, repository: info.repository, beside: beside,
                            placement: pane.placement, edge: pane.edge, anchor: pane.beside,
                            share: pane.share, dock: pane.dock ? true : nil)
            record = Sessions.record(info)
        case .terminal(nil, let directory, let command):
            let repository = try await repository(pane, client: client, target: target)
            try refuseProject(repository)
            let session = try await Sessions.start(in: repository, directory: directory, command: command, client: client,
                                                   target: target)
            shown = AppPane(kind: .terminal, session: session.id, repository: session.repository, beside: beside,
                            placement: pane.placement, edge: pane.edge, anchor: pane.beside,
                            share: pane.share, dock: pane.dock ? true : nil)
            record = Sessions.record(session)
        case .agent(let name, let text):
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
                            provider: snapshot.provider, beside: beside, placement: pane.placement,
                            edge: pane.edge, anchor: pane.beside, share: pane.share, dock: pane.dock ? true : nil)
            record = agentRecord(snapshot)
            started = snapshot
            message = text
        case .fork(let agent, let selector, let text):
            guard let source = agent.flatMap(SessionId.init(string:)) ?? Agents.hostingAgent(server: client.server.server)
            else { throw CLIError("give an agent ID; this isn't a Tab agent on that server") }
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
            if let access = pane.start.access, access != snapshot.accessMode {
                do {
                    snapshot = try await client.agentChat(.setAccess(session: snapshot.session, mode: access))
                } catch {
                    _ = try? await client.agentChat(.close(session: snapshot.session))
                    throw CLIError("could not give the fork \(access.title): \(CLI.message(error))")
                }
            }
            shown = AppPane(kind: .agent, session: snapshot.session, repository: snapshot.repository,
                            provider: snapshot.provider, beside: beside, placement: pane.placement,
                            edge: pane.edge, anchor: pane.beside, share: pane.share, dock: pane.dock ? true : nil)
            record = agentRecord(snapshot)
            started = snapshot
            message = text
        case .browser, .simulator, .editor, .diff:
            return
        }
        if App.overSSH {
            let repo = try await Repositories.resolve(shown.repository.description, client: client, target: target)
            let paneContent: PaneContent = shown.kind == .agent
                ? .agent(session: shown.session, provider: shown.provider ?? .claude)
                : .terminal(session: shown.session)
            try await showOnServer(paneContent, in: repo, pane: pane, caller: beside, client: client)
        } else {
            do {
                _ = try App.call(.show(shown), timeout: try App.replyTime(), startApp: !App.isRemoteServer)
            } catch AppSocketError.notRunning {
                let repo = try await Repositories.resolve(shown.repository.description, client: client, target: target)
                let paneContent: PaneContent = shown.kind == .agent
                    ? .agent(session: shown.session, provider: shown.provider ?? .claude)
                    : .terminal(session: shown.session)
                try await showOnServer(paneContent, in: repo, pane: pane, caller: beside, client: client)
            } catch {
                throw CLIError("started \(shown.session), but could not show it: \(CLI.message(error))")
            }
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
        guard let repository = try? await repository(pane, client: client, target: target) else { return }
        try refuseProject(repository)
    }

    /// In a project, a new agent pane with a message starts a thread there
    /// instead, as `tab thread new` does, and one without a message is refused; nil
    /// elsewhere, or with a worktree, which is a repository of its own.
    static func thread(_ pane: CLIPane, provider: String?, message: String?, client: ServerClient,
                       target: Target) async throws -> AgentChatSnapshot? {
        guard pane.placement == .pane, pane.start.worktree == nil else { return nil }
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

    /// Converts a resolved `AppNewPane.Content` into the server-side `PaneContent` for `TabStore`.
    static func paneContent(_ content: AppNewPane.Content, in repository: RepositoryDescriptor) throws -> PaneContent {
        func relative(_ path: String) -> String {
            let root = repository.directory.rawValue
            let prefix = root.hasSuffix("/") ? root : root + "/"
            return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
        }
        switch content {
        case .simulator(let simulator): return .simulator(simulator)
        case .editor(let path, _):
            return .editor(path: try PaneContent.relativePath(relative(path)))
        case .diff(let path, let staged):
            return .diff(path: try PaneContent.relativePath(relative(path)), staged: staged)
        }
    }

    /// Adds a pane directly into `tabd`'s `TabStore` so connected desktop and mobile clients
    /// receive it immediately, even on a headless Tab server or over SSH.
    @discardableResult
    static func showOnServer(_ content: PaneContent, in repository: RepositoryDescriptor, pane: CLIPane,
                             caller: SessionId?, client: ServerClient) async throws -> PaneId? {
        try refuseProject(repository)
        let snapshot = try await client.tabs()
        let catalog = try await client.catalog().repositories
        let projects = Set(catalog.filter(\.isProject).map(\.id))

        if let session = content.activitySession,
           let existing = snapshot.repositories.lazy.flatMap(\.tabs).flatMap(\.panes)
               .first(where: { $0.content.activitySession == session }) {
            return existing.id
        }
        if case .editor = content,
           let existing = snapshot.tabs(repository.id).lazy.flatMap(\.panes)
               .first(where: { $0.content == content }) {
            return existing.id
        }
        if case .diff = content,
           let existing = snapshot.tabs(repository.id).lazy.flatMap(\.panes)
               .first(where: { $0.content == content }) {
            return existing.id
        }

        let newPane = Pane(content: content)
        if pane.placement == .tab, repository.home {
            _ = try await client.mutateTabs(TabIntent(mutation: .createTab(repository: repository.id, tab: Tab(pane: newPane), after: nil)))
            return newPane.id
        }

        let anchor: PaneId?
        var explicitAnchor: PaneId?
        let callerPane = caller.flatMap { findServerPane(showing: $0, in: snapshot) }
        if let named = pane.beside {
            let resolved = try resolveServerPane(named, in: snapshot, caller: caller)
            guard !projects.contains(resolved.repository) else {
                throw CLIError("that pane is in a project, which can't split; open panes in a repository or worktree tab instead")
            }
            anchor = resolved.pane
            explicitAnchor = resolved.pane
        } else if let callerPane,
                  !projects.contains(callerPane.repository),
                  pane.repository == nil || callerPane.repository == repository.id {
            anchor = callerPane.pane
        } else if !repository.home, let existing = snapshot.tabs(repository.id).first,
                  let leaf = existing.layout.leaves.last {
            anchor = leaf
        } else {
            anchor = nil
        }

        guard let anchor,
              let targetTab = snapshot.repositories.lazy.flatMap(\.tabs).first(where: { $0.layout.contains(anchor) }) else {
            _ = try await client.mutateTabs(TabIntent(mutation: .createTab(repository: repository.id, tab: Tab(pane: newPane), after: nil)))
            return newPane.id
        }

        let simulatorName: String? = if case .simulator(let simulator) = content { simulator.name } else { nil }
        let plan = PaneComposition.plan(
            for: PaneKind(content),
            simulatorName: simulatorName,
            in: targetTab,
            caller: callerPane?.pane,
            explicitEdge: pane.edge,
            explicitAnchor: explicitAnchor,
            explicitSharePercent: pane.share,
            dock: pane.dock,
            viewport: nil
        ) ?? PaneComposition.Plan(anchor: anchor, edge: pane.edge ?? .right)

        if let pre = plan.preDock {
            _ = try await client.mutateTabs(TabIntent(mutation: .dockPane(pre.pane, anchor: pre.anchor, edge: pre.edge, level: 0)))
            if let ratio = pre.firstRatio {
                let updated = try await client.tabs()
                if let tab = updated.repositories.lazy.flatMap(\.tabs).first(where: { $0.id == targetTab.id }),
                   let change = tab.layout.resize(pre.anchor, to: ratio, along: pre.edge.axis),
                   let split = tab.layout.anchor(at: change.path) {
                    _ = try await client.mutateTabs(TabIntent(mutation: .setRatio(tab.id, split: split, ratio: change.ratio)))
                }
            }
        }
        _ = try await client.mutateTabs(TabIntent(mutation: .insertPane(newPane, anchor: plan.anchor, edge: plan.edge)))
        if plan.wholeEdge {
            _ = try await client.mutateTabs(TabIntent(mutation: .positionPane(newPane.id, edge: plan.edge, share: plan.share ?? 0.5)))
        } else if let share = plan.share {
            let updated = try await client.tabs()
            if let tab = updated.repositories.lazy.flatMap(\.tabs).first(where: { $0.id == targetTab.id }),
               let change = tab.layout.resize(newPane.id, to: share, along: plan.edge.axis),
               let split = tab.layout.anchor(at: change.path) {
                _ = try await client.mutateTabs(TabIntent(mutation: .setRatio(tab.id, split: split, ratio: change.ratio)))
            }
        }
        return newPane.id
    }

    static func findServerPane(showing session: SessionId,
                               in snapshot: TabsSnapshot) -> (repository: RepositoryId, pane: PaneId)? {
        for repo in snapshot.repositories {
            for tab in repo.tabs {
                if let pane = tab.panes.first(where: { $0.content.activitySession == session }) {
                    return (repo.repository, pane.id)
                }
            }
        }
        return nil
    }

    static func resolveServerPane(_ selector: String, in snapshot: TabsSnapshot,
                                  caller: SessionId?) throws -> (repository: RepositoryId, pane: PaneId) {
        let name = selector.trimmingCharacters(in: .whitespaces)
        let word = name.lowercased()
        let callerPane = caller.flatMap { findServerPane(showing: $0, in: snapshot) }
        if word.isEmpty || word == "self" {
            guard let callerPane else {
                throw CLIError("this command doesn't run in a Tab pane; name a pane from tab pane list")
            }
            return callerPane
        }
        if let direction = Direction(rawValue: word) {
            guard let callerPane,
                  let tab = snapshot.repositories.lazy.flatMap(\.tabs).first(where: { $0.layout.contains(callerPane.pane) }),
                  let neighbor = tab.layout.neighbor(of: callerPane.pane, direction) else {
                throw CLIError("no pane is \(word) of yours; run tab pane list")
            }
            return (callerPane.repository, neighbor)
        }
        var entries: [(repository: RepositoryId, pane: Pane)] = []
        for repo in snapshot.repositories {
            for tab in repo.tabs {
                for pane in tab.panes { entries.append((repo.repository, pane)) }
            }
        }
        func unique(_ matches: [(repository: RepositoryId, pane: Pane)]) throws -> (RepositoryId, PaneId) {
            let uniqueIds = Set(matches.map(\.pane.id))
            guard uniqueIds.count == 1, let first = matches.first else {
                throw CLIError("\(name) names more than one pane; use its ID from tab pane list")
            }
            return (first.repository, first.pane.id)
        }
        if let uuid = UUID(uuidString: name) {
            let matched = entries.filter { $0.pane.id.uuid == uuid || $0.pane.content.activitySession?.uuid == uuid }
            guard let first = matched.first else { throw CLIError("no pane is named \(name); run tab pane list") }
            return (first.repository, first.pane.id)
        }
        if SessionName.isName(word) {
            let named = entries.filter { $0.pane.content.activitySession.map(SessionName.of) == word }
            if !named.isEmpty { return try unique(named) }
        }
        let hexPrefix = word.count >= 4 && word.count < 36
            && word.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdef-").contains($0) }
        if hexPrefix {
            let started = entries.filter {
                $0.pane.id.description.hasPrefix(word) || $0.pane.content.activitySession?.description.hasPrefix(word) == true
            }
            if !started.isEmpty { return try unique(started) }
        }
        let titled = entries.filter { $0.pane.title.compare(name, options: [.caseInsensitive]) == .orderedSame }
        guard !titled.isEmpty else { throw CLIError("no pane is named \(name); run tab pane list") }
        return try unique(titled)
    }

    static func position(_ rect: UnitRect) -> String {
        let tolerance = 0.001
        let across = rect.width > 1 - tolerance ? nil
            : rect.x < tolerance ? "left" : rect.x + rect.width > 1 - tolerance ? "right" : "middle"
        let down = rect.height > 1 - tolerance ? nil
            : rect.y < tolerance ? "top" : rect.y + rect.height > 1 - tolerance ? "bottom" : "middle"
        switch (down, across) {
        case (nil, nil): return "whole"
        case (let down?, nil): return down
        case (nil, let across?): return across
        case ("middle", "middle"): return "center"
        case (let down?, let across?): return "\(down) \(across)"
        }
    }
}

/// `pane list`, `focus`, `close`, `zoom`, `move`, `swap`, `resize` and
/// `equalize`, `tab list` and `tab close`: one request to the app, which names
/// panes against the one this command runs in.
enum PaneControl {
    /// How long the user has to answer the app's question before a pane closes.
    static let closeTime: TimeInterval = 120

    static func run(_ control: AppPaneControl, json: Bool, host: String? = nil) async throws {
        var control = control
        let environment = ProcessInfo.processInfo.environment
        control.caller = (environment["TAB_AGENT_ID"] ?? environment["TAB_SESSION_ID"]).flatMap(SessionId.init(string:))
        if control.action == .list, let host {
            let resolved = try Hosts.resolve(host)
            if case .remote = resolved {
                return try await listFromServer(all: control.all ?? false, caller: nil, resolved: resolved,
                                                json: json, tabsOnly: false)
            }
            control.host = "local"
        }
        if App.overSSH {
            if control.action == .list {
                let resolved = try Hosts.resolve(control.host)
                let caller = resolved == .local ? control.caller : nil
                return try await listFromServer(all: control.all ?? false, caller: caller, resolved: resolved,
                                                json: json, tabsOnly: false)
            }
            if try await controlOnServer(control, json: json) { return }
            throw CLIError("panes are in the app on this Mac, not over SSH")
        }
        let reply: JSONValue
        do {
            let extra = [.close, .closeTab].contains(control.action) ? closeTime : 0
            let startApp = !App.isRemoteServer && control.action == .list
            reply = try App.call(.pane(control), timeout: try App.replyTime() + extra, startApp: startApp)
        } catch AppSocketError.notRunning {
            if control.action == .list {
                let resolved = try Hosts.resolve(control.host)
                let caller = resolved == .local ? control.caller : nil
                return try await listFromServer(all: control.all ?? false, caller: caller, resolved: resolved,
                                                json: json, tabsOnly: false)
            }
            if try await controlOnServer(control, json: json) { return }
            throw AppSocketError.notRunning
        } catch AppSocketError.failed(let message) where control.action == .list && control.host != nil
            && message.hasPrefix("no host is named") {
            let resolved = try Hosts.resolve(control.host)
            let caller = resolved == .local ? control.caller : nil
            return try await listFromServer(all: control.all ?? false, caller: caller, resolved: resolved,
                                            json: json, tabsOnly: false)
        } catch AppSocketError.failed(let message) where message.hasPrefix("unknown command") {
            let command = control.action == .closeTab ? "tab close" : "pane \(control.action.rawValue)"
            throw CLIError("this Tab app doesn't know tab \(command); update Tab")
        }
        guard control.action == .list else { return Output.ok(json: json) }
        try printList(reply, json: json, tabsOnly: false)
    }

    /// Runs layout-mutating pane commands directly against `tabd` when no local
    /// app is running or over SSH, so remote agents can arrange and resize panes.
    private static func controlOnServer(_ control: AppPaneControl, json: Bool) async throws -> Bool {
        switch control.action {
        case .move, .position, .swap, .resize, .equalize:
            break
        case .list, .focus, .close, .zoom, .closeTab:
            return false
        }
        let target = Target(host: nil)
        let client = try await target.connect(start: true)
        defer { client.close() }
        let snapshot = try await client.tabs()
        func tab(holding pane: PaneId) -> Tab? {
            snapshot.repositories.lazy.flatMap(\.tabs).first { $0.layout.contains(pane) }
        }
        switch control.action {
        case .move:
            let pane = try Panes.resolveServerPane(control.pane ?? "self", in: snapshot, caller: control.caller).pane
            let anchor = try Panes.resolveServerPane(control.other ?? "self", in: snapshot, caller: control.caller).pane
            guard pane != anchor else { throw CLIError("can't move a pane beside itself") }
            guard let edge = control.edge else { throw CLIError("give the side to move the pane to") }
            guard let found = tab(holding: pane), found.layout.contains(anchor) else {
                throw CLIError("both panes must be in the same tab")
            }
            _ = try await client.mutateTabs(TabIntent(mutation: .dockPane(pane, anchor: anchor, edge: edge, level: 0)))
        case .position:
            let pane = try Panes.resolveServerPane(control.pane ?? "self", in: snapshot, caller: control.caller).pane
            guard let edge = control.edge else { throw CLIError("give the edge to dock the pane to") }
            guard let found = tab(holding: pane), found.layout.leaves.count > 1 else {
                throw CLIError("positioning a pane requires another pane in the tab")
            }
            let share = PaneComposition.share(fromPercent: control.percent ?? 50)
            _ = try await client.mutateTabs(TabIntent(mutation: .positionPane(pane, edge: edge, share: share)))
        case .swap:
            let pane = try Panes.resolveServerPane(control.pane ?? "self", in: snapshot, caller: control.caller).pane
            let other = try Panes.resolveServerPane(control.other ?? "self", in: snapshot, caller: control.caller).pane
            guard pane != other else { throw CLIError("can't swap a pane with itself") }
            guard let found = tab(holding: pane), found.layout.contains(other) else {
                throw CLIError("both panes must be in the same tab")
            }
            _ = try await client.mutateTabs(TabIntent(mutation: .swapPanes(pane, other)))
        case .resize:
            let pane = try Panes.resolveServerPane(control.pane ?? "self", in: snapshot, caller: control.caller).pane
            guard let percent = control.percent, (1 ... 100).contains(percent), let axis = control.axis else {
                throw CLIError("give the share of the tab, from 1 to 100 percent")
            }
            guard let found = tab(holding: pane),
                  let change = found.layout.resize(pane, to: Double(percent) / 100, along: axis),
                  let split = found.layout.anchor(at: change.path) else {
                throw CLIError("no pane is \(axis == .horizontal ? "left or right of" : "above or below") it to give it room")
            }
            _ = try await client.mutateTabs(TabIntent(mutation: .setRatio(found.id, split: split, ratio: change.ratio)))
        case .equalize:
            let pane = try Panes.resolveServerPane(control.pane ?? "self", in: snapshot, caller: control.caller).pane
            guard let found = tab(holding: pane) else { throw CLIError("that pane is in no tab") }
            _ = try await client.mutateTabs(TabIntent(mutation: .equalize(found.id)))
        case .list, .focus, .close, .zoom, .closeTab:
            return false
        }
        Output.ok(json: json)
        return true
    }

    static func listTabs(host: String?, directServer: Bool, json: Bool) async throws {
        if directServer, let host {
            let resolved = try Hosts.resolve(host)
            if case .remote = resolved {
                return try await listFromServer(all: true, caller: nil, resolved: resolved, json: json, tabsOnly: true)
            }
        }
        let environment = ProcessInfo.processInfo.environment
        let caller = (environment["TAB_AGENT_ID"] ?? environment["TAB_SESSION_ID"]).flatMap(SessionId.init(string:))
        let filter = directServer && host != nil ? "local" : host
        if App.overSSH {
            let resolved = try Hosts.resolve(filter)
            return try await listFromServer(all: true, caller: resolved == .local ? caller : nil,
                                            resolved: resolved, json: json, tabsOnly: true)
        }
        let request = AppPaneControl(.list, all: true, caller: caller, host: filter)
        let reply: JSONValue
        do {
            reply = try App.call(.pane(request), timeout: try App.replyTime(), startApp: true)
        } catch AppSocketError.notRunning {
            let resolved = try Hosts.resolve(filter)
            return try await listFromServer(all: true, caller: resolved == .local ? caller : nil,
                                            resolved: resolved, json: json, tabsOnly: true)
        } catch AppSocketError.failed(let message) where filter != nil && message.hasPrefix("no host is named") {
            let resolved = try Hosts.resolve(filter)
            return try await listFromServer(all: true, caller: resolved == .local ? caller : nil,
                                            resolved: resolved, json: json, tabsOnly: true)
        }
        try printList(reply, json: json, tabsOnly: true)
    }

    private static func printList(_ reply: JSONValue, json: Bool, tabsOnly: Bool) throws {
        if json { return Output.json(reply) }
        guard case .array(let tabs)? = reply["tabs"] else { throw CLIError("invalid reply from Tab") }
        if tabsOnly {
            let rows: [JSONValue] = tabs.map { tab in
                guard case .object(var fields) = tab else { return tab }
                var sessions: [String] = []
                if case .array(let panes)? = fields["panes"] {
                    sessions = panes.compactMap { $0["session"]?.string }
                }
                fields["sessions"] = .string(sessions.joined(separator: ","))
                return .object(fields)
            }
            return Output.list(rows, columns: tabColumns, json: false)
        }
        for tab in tabs {
            guard case .array(let panes)? = tab["panes"] else { continue }
            Output.list(panes, columns: columns, json: false)
        }
    }

    /// Reads tabs directly from `tabd` when running over SSH, targeting a
    /// remote server with `--host`, or without a local desktop app.
    private static func listFromServer(all: Bool, caller: SessionId?, resolved: HostResolver.Resolved,
                                       json: Bool, tabsOnly: Bool) async throws {
        let target: Target
        let hostToken: String
        let hostName: String
        let serverId: String
        let isLocal: Bool
        switch resolved {
        case .local:
            target = Target(host: nil)
            hostToken = "local"
            hostName = MachineInfo.current().name
            serverId = ServerId.local.description
            isLocal = true
        case .remote(let sshTarget, let name, let id):
            target = Target(host: sshTarget)
            hostToken = sshTarget.isCustomCommand ? (name ?? sshTarget.destination) : sshTarget.destination
            hostName = name ?? sshTarget.destination
            serverId = id ?? sshTarget.destination
            isLocal = false
        }
        let client = try await target.connect(start: true)
        defer { client.close() }
        let (snapshot, catalog) = try await target.explaining {
            let snapshot = try await client.tabs()
            let catalog = Dictionary(uniqueKeysWithValues: try await client.catalog().repositories.map { ($0.id, $0) })
            return (snapshot, catalog)
        }
        let resolvedServerId = isLocal ? serverId : (serverId == hostToken ? client.server.server.description : serverId)
        let callerPane = caller.flatMap { Panes.findServerPane(showing: $0, in: snapshot)?.pane }
        var pairs: [(RepositoryDescriptor, Tab)] = []
        for entry in snapshot.repositories {
            guard let repo = catalog[entry.repository] else { continue }
            for tab in entry.tabs { pairs.append((repo, tab)) }
        }
        if !all, let callerPane, let own = pairs.first(where: { $0.1.layout.contains(callerPane) }) {
            pairs = [own]
        }
        let tabValues: [JSONValue] = pairs.map { repo, tab in
            let panes: [JSONValue] = tab.layout.rects.compactMap { id, rect -> JSONValue? in
                guard let pane = tab.pane(id) else { return nil }
                var flags: [String] = []
                if id == callerPane { flags.append("self") }
                if tab.zoomed == id { flags.append("zoomed") }
                var fields: [String: JSONValue] = [
                    "id": .string(id.description),
                    "kind": .string(kindName(pane.content)),
                    "position": .string(Panes.position(rect)),
                    "flags": .string(flags.joined(separator: ",")),
                    "title": .string(pane.title),
                    "repository": .string(repo.name),
                    "tab": .string(tab.id.description),
                    "host": .string(hostToken),
                    "hostName": .string(hostName),
                    "serverId": .string(resolvedServerId),
                    "local": .bool(isLocal),
                    "x": .int(Int64((rect.x * 100).rounded())),
                    "y": .int(Int64((rect.y * 100).rounded())),
                    "width": .int(Int64((rect.width * 100).rounded())),
                    "height": .int(Int64((rect.height * 100).rounded())),
                ]
                if let session = pane.content.activitySession {
                    fields["session"] = .string(session.description)
                    fields["sessionName"] = .string(SessionName.of(session))
                }
                if case .agent(_, let provider) = pane.content {
                    fields["provider"] = .string(provider.rawValue)
                }
                if case .simulator(let simulator) = pane.content, let name = simulator.name {
                    fields["simulator"] = .string(name)
                }
                return .object(fields)
            }
            let titled = tab.customTitle ?? (repo.home ? tab.panes.first.map(\.title) ?? repo.name : repo.name)
            return .object([
                "id": .string(tab.id.description),
                "title": .string(titled),
                "repository": .string(repo.name),
                "repositoryId": .string(repo.id.description),
                "directory": .string(repo.directory.rawValue),
                "kind": .string(repo.home ? "home" : repo.kind == .worktree ? "worktree"
                    : repo.isProject ? "project" : "repository"),
                "shown": .bool(false),
                "host": .string(hostToken),
                "hostName": .string(hostName),
                "serverId": .string(resolvedServerId),
                "local": .bool(isLocal),
                "panes": .array(panes),
            ])
        }
        let reply = JSONValue.object(["tabs": .array(tabValues)])
        try printList(reply, json: json, tabsOnly: tabsOnly)
    }

    private static func kindName(_ content: PaneContent) -> String {
        switch content {
        case .terminal: "terminal"
        case .agent: "agent"
        case .browser: "browser"
        case .simulator: "simulator"
        case .editor: "editor"
        case .diff: "diff"
        }
    }

    /// The columns `pane list` prints.
    static let columns = ["id", "kind", "position", "flags", "title", "session", "repository", "tab", "host"]

    /// The columns `tab list` prints.
    static let tabColumns = ["id", "host", "kind", "repository", "shown", "title", "sessions"]
}
