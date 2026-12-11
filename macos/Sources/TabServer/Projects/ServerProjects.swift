import CryptoKit
import Foundation
import TabCore
import TabProtocol

/// Projects: a managed folder (`ProjectStore`), a catalog entry of
/// kind `.project`, a coordinator conversation shown in the project's one tab, and the
/// threads started under it (in the project folder or in isolated repository worktrees).
extension Server {
    /// Answers a `ProjectRequest`. `caller` is the agent conversation asking, nil
    /// for the user. Blocks while agents start; call it off the connection's worker.
    func project(_ request: ProjectRequest, caller: SessionId?) throws -> ProjectReply {
        switch request {
        case .create(let create):
            try userOnly(caller, "create projects")
            return try createProject(create)
        case .list:
            let projects = catalog.repositories().filter(\.isProject).map(\.id)
            return .list(projects.compactMap { try? projectStore.snapshot($0) })
        case .read(let project):
            try projectDescriptor(project)
            return .snapshot(try projectStore.snapshot(project))
        case .update(let update):
            try userOnly(caller, "change a project's settings")
            return .snapshot(try updateProject(update))
        case .delete(let project):
            try userOnly(caller, "delete projects")
            try projectDescriptor(project)
            // Also stop any project threads executing in separate repositories or worktrees.
            let extraThreads = agents.snapshots(project: project)
                .filter { $0.repository != project && $0.status != .closed }
                .map(\.session)
            for session in extraThreads {
                _ = try? Self.wait { _ = try await self.agents.handle(.close(session: session)) }
            }
            releaseLanes(project: project)
            _ = try mutateRepository(RepositoryIntent(mutation: .delete(project)))
            try projectStore.remove(project)
            return .deleted(project)
        case .listThreads(let project):
            try projectDescriptor(project)
            return .threads(projectThreads(project))
        case .createThread(let thread):
            return .thread(try createProjectThread(thread, caller: caller))
        case .compareThreads(let project, let title, let prompt, let providers, let group, let repositories, let worktree):
            return .threads(try compareProjectThreads(
                project: project, title: title, prompt: prompt, providers: providers,
                group: group, repositories: repositories, worktree: worktree, caller: caller))
        case .archiveThread(let project, let thread, let archived):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "archive its threads")
            try agents.setThreadArchived(thread, in: project, archived: archived)
            projectStore.touched()
            return .threads(projectThreads(project))
        case .laneStatus(let project, let thread):
            try projectDescriptor(project)
            return .lanes(try laneStatus(project: project, thread: thread, caller: caller))
        case .mergeThread(let project, let thread, let clean):
            try projectDescriptor(project)
            let outcomes = try mergeThread(project: project, thread: thread, clean: clean, caller: caller)
            return .merged(outcomes: outcomes, threads: projectThreads(project))
        case .cleanThread(let project, let thread, let force):
            try projectDescriptor(project)
            try cleanThread(project: project, thread: thread, force: force, caller: caller)
            return .threads(projectThreads(project))
        case .resetCoordinator(let project, let carrySummary):
            try userOnly(caller, "reset a project's coordinator")
            return .snapshot(try resetProjectCoordinator(project, carrySummary: carrySummary))
        case .readFile(let project, let kind, let name):
            try projectDescriptor(project)
            return .fileContent(name: name, data: try projectStore.read(project, kind: kind, name: name))
        case .writeMemory(let project, let name, let content):
            try projectDescriptor(project)
            try projectStore.writeMemory(project, name: name, content: content)
            return .snapshot(try projectStore.snapshot(project))
        case .appendMemory(let project, let name, let content):
            try projectDescriptor(project)
            try projectStore.appendMemory(project, name: name, content: content)
            return .snapshot(try projectStore.snapshot(project))
        case .deleteFile(let project, let kind, let name):
            try projectDescriptor(project)
            try projectStore.delete(project, kind: kind, name: name)
            return .snapshot(try projectStore.snapshot(project))
        case .uploadContextFile(let project, let name, let data):
            try projectDescriptor(project)
            try projectStore.addContextFile(project, name: name, data: data)
            return .snapshot(try projectStore.snapshot(project))
        case .importContextUpload(let project, let uploadPath, let name):
            try projectDescriptor(project)
            try projectStore.importContextFile(project, from: try uploadedFile(uploadPath), name: name)
            return .snapshot(try projectStore.snapshot(project))
        }
    }

    /// The router shared by thread creation, comparisons and automatic rate-limit failover.
    func makeModelRouter() -> AgentModelRouter {
        let providersStore = agentProviders
        let limitsService = agentUsageLimits
        let catalogService = agentModelCatalog
        return AgentModelRouter(
            providersState: { providersStore.state() },
            usageLimits: { await limitsService.snapshot(maxWait: 2) },
            models: { repo, config in
                (try? await catalogService.handle(.init(repository: repo, provider: config.kind, providerID: config.id)))?.models ?? []
            })
    }

    /// What agents in a project are told of it, read from its folder now.
    static func projectContext(_ store: ProjectStore, catalog: Catalog, project: RepositoryDescriptor,
                               session: SessionId, lanes: [ProjectLane] = []) -> AgentContext.Repository.Kind? {
        guard project.isProject, let snapshot = try? store.snapshot(project.id) else { return nil }
        let isCoordinator = session == snapshot.config.coordinatorSession
        let routingSummary = isCoordinator ? Self.routingSummary(snapshot.config.routing) : nil
        return .project(AgentContext.Repository.ProjectInfo(
            isCoordinator: isCoordinator, description: snapshot.config.description,
            instructions: snapshot.config.instructions, memory: snapshot.memory,
            memoryFiles: snapshot.memoryFiles.map(\.name), contextFiles: snapshot.contextFiles.map(\.name),
            threadAuto: snapshot.config.threadAuto,
            routingSummary: routingSummary,
            repositories: linkedRepositories(snapshot.config, catalog: catalog),
            onlyLinkedRepositories: snapshot.config.onlyLinkedRepositories,
            lanes: lanes.map { lane in
                AgentContext.Repository.Lane(repository: (try? catalog.repository(lane.repository))?.name ?? lane.name,
                                             directory: lane.directory, branch: lane.branch, base: lane.base)
            }))
    }

    /// The project's linked repositories the catalog still has, as agents are told of them.
    static func linkedRepositories(_ config: ProjectConfig, catalog: Catalog?) -> [AgentContext.Repository.Linked] {
        config.repositories.compactMap { link in
            guard let repository = try? catalog?.repository(link.repository) else { return nil }
            return AgentContext.Repository.Linked(name: repository.name, directory: repository.directory.rawValue,
                                                  note: link.note, baseBranch: link.baseBranch)
        }
    }

    /// Fingerprint + compact reminder for an already-running project session whenever project
    /// instructions, memory or shared files changed on disk since its last turn.
    static func projectContextDelta(_ store: ProjectStore, catalog: Catalog? = nil,
                                    project: ProjectId) -> (fingerprint: String, delta: String)? {
        guard let snapshot = try? store.snapshot(project) else { return nil }
        let memoryFiles = snapshot.memoryFiles.map(\.name)
        let contextFiles = snapshot.contextFiles.map(\.name)
        let linked = linkedRepositories(snapshot.config, catalog: catalog)
        let repositories = AgentContext.linkedRepositoriesText(linked, only: snapshot.config.onlyLinkedRepositories)
        let material = [
            snapshot.config.description,
            snapshot.config.instructions,
            snapshot.memory,
            memoryFiles.joined(separator: "\n"),
            contextFiles.joined(separator: "\n"),
            repositories ?? "",
        ].joined(separator: "\0")
        let digest = SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
        var parts = ["<project-context-updated>"]
        let goal = snapshot.config.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !goal.isEmpty { parts.append("## Project goal\n\n\(goal)") }
        let instructions = snapshot.config.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instructions.isEmpty { parts.append("## Project instructions\n\n\(instructions)") }
        let memory = snapshot.memory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !memory.isEmpty {
            let maxBytes = AgentContext.maxInlineMemoryBytes
            if memory.utf8.count > maxBytes {
                let prefix = AgentSessions.utf8Prefix(memory, bytes: maxBytes)
                parts.append("## Project memory (MEMORY.md, truncated)\n\n\(prefix)\n\n[…truncated]")
            } else {
                parts.append("## Project memory (MEMORY.md)\n\n\(memory)")
            }
        }
        if !memoryFiles.isEmpty {
            parts.append("Memory notes in `memory/`: " + memoryFiles.map { "`\($0)`" }.joined(separator: ", "))
        }
        if !contextFiles.isEmpty {
            parts.append("Shared files in `files/`: " + contextFiles.map { "`\($0)`" }.joined(separator: ", "))
        }
        if let repositories { parts.append(repositories) }
        parts.append("</project-context-updated>")
        return (digest, parts.joined(separator: "\n\n"))
    }

    static func routingSummary(_ routing: ProjectModelRouting) -> String {
        let pool = routing.allowedProviders.map { $0.isEmpty ? "all enabled providers" : $0.joined(separator: ", ") }
            ?? "all enabled providers"
        switch routing.mode {
        case .dynamic:
            return "Dynamic (\(routing.defaultProfile.rawValue) default, pool: \(pool), limit policy: \(routing.rateLimitPolicy.title.lowercased()))."
        case .fixed:
            return "Fixed thread default (limit policy: \(routing.rateLimitPolicy.title.lowercased())). You can still override per thread with `--profile` or `--provider`."
        }
    }

    // MARK: Projects

    private func createProject(_ create: ProjectCreate) throws -> ProjectReply {
        let id = RepositoryId()
        let name = create.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date()
        let routing = create.routing ?? ProjectModelRouting(
            mode: .fixed, rateLimitPolicy: create.autoContinueOnReset ? .waitForReset : .stop)
        let autoContinue = create.autoContinueOnReset || routing.rateLimitPolicy != .stop
        var config = ProjectConfig(
            project: id, name: name, icon: create.icon, description: create.description, instructions: create.instructions,
            coordinatorProvider: create.coordinatorProvider, coordinatorProviderID: create.coordinatorProviderID,
            coordinatorModel: create.coordinatorModel, coordinatorEffort: create.coordinatorEffort,
            threadProvider: create.threadProvider, threadProviderID: create.threadProviderID, threadModel: create.threadModel,
            threadEffort: create.threadEffort, autoContinueOnReset: autoContinue, routing: routing,
            repositories: try checkedLinks(create.repositories), onlyLinkedRepositories: create.onlyLinkedRepositories,
            createdAt: now, updatedAt: now)
        let folder = try projectStore.create(config)
        let descriptor = RepositoryDescriptor(id: id, directory: ServerPath(folder.path), name: name, kind: .project)
        do {
            _ = try mutateRepository(RepositoryIntent(mutation: .create(descriptor)))
        } catch {
            try? projectStore.remove(id)
            throw error
        }
        do {
            let (provider, providerID) = resolveProvider(create.coordinatorProvider, create.coordinatorProviderID)
            let start = AgentProjectStart(project: id, provider: provider, providerID: providerID,
                                          model: create.coordinatorModel, effort: create.coordinatorEffort,
                                          autoResume: autoContinue)
            let agents = self.agents
            try Self.wait { _ = try await agents.start(start) }
            config = try projectStore.update(id) {
                $0.coordinatorSession = start.session
                $0.coordinatorProvider = provider
                $0.coordinatorProviderID = providerID
            }
            let pane = Pane(content: .agent(session: start.session, provider: provider))
            _ = try mutateTabs(TabIntent(mutation: .createTab(repository: id, tab: Tab(pane: pane), after: nil)))
        } catch {
            ServerLog.error("project \(id) not created: \(error)")
            _ = try? mutateRepository(RepositoryIntent(mutation: .delete(id)))
            try? projectStore.remove(id)
            throw error
        }
        ServerLog.info("project \(id) created with coordinator \(config.coordinatorSession?.description ?? "none")")
        return .created(project: (try? catalog.repository(id)) ?? descriptor, snapshot: try projectStore.snapshot(id))
    }

    /// `links` with each repository checked: in the catalog, and not Home, a project or a worktree.
    private func checkedLinks(_ links: [ProjectRepositoryLink]) throws -> [ProjectRepositoryLink] {
        try links.map { link in
            let repository = try catalog.repository(link.repository)
            if repository.home || repository.isProject {
                throw ServiceError(.badRequest, "\(repository.name) can't be linked; link repositories the project works in.")
            }
            if repository.kind == .worktree {
                throw ServiceError(.badRequest, "\(repository.name) is a worktree; link the repository it belongs to.")
            }
            var link = link
            link.note = link.note?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            link.baseBranch = link.baseBranch?.trimmingCharacters(in: .whitespaces).nilIfEmpty
            return link
        }
    }

    private func updateProject(_ update: ProjectUpdate) throws -> ProjectSnapshot {
        let project = update.project
        try projectDescriptor(project)
        let links = try update.repositories.map(checkedLinks)
        let before = try projectStore.config(project)
        let after = try projectStore.update(project) { config in
            if let name = update.name { config.name = name.trimmingCharacters(in: .whitespacesAndNewlines) }
            if update.clearIcon { config.icon = nil } else if let icon = update.icon { config.icon = icon }
            if let description = update.description { config.description = description }
            if let instructions = update.instructions { config.instructions = instructions }
            if update.clearCoordinatorProvider {
                config.coordinatorProvider = nil
                config.coordinatorProviderID = nil
                config.coordinatorModel = nil
                config.coordinatorEffort = nil
            } else {
                if let provider = update.coordinatorProvider { config.coordinatorProvider = provider }
                if let id = update.coordinatorProviderID { config.coordinatorProviderID = id }
                if update.clearCoordinatorModel {
                    config.coordinatorModel = nil
                    config.coordinatorEffort = nil
                } else {
                    if let model = update.coordinatorModel { config.coordinatorModel = model }
                    if let effort = update.coordinatorEffort { config.coordinatorEffort = effort }
                }
            }
            if update.clearThreadProvider {
                config.threadProvider = nil
                config.threadProviderID = nil
                config.threadModel = nil
                config.threadEffort = nil
            } else {
                if let provider = update.threadProvider { config.threadProvider = provider }
                if let id = update.threadProviderID { config.threadProviderID = id }
                if update.clearThreadModel {
                    config.threadModel = nil
                    config.threadEffort = nil
                } else {
                    if let model = update.threadModel { config.threadModel = model }
                    if let effort = update.threadEffort { config.threadEffort = effort }
                }
            }
            if let routing = update.routing {
                config.routing = routing
                config.threadAuto = routing.mode == .dynamic
                config.autoContinueOnReset = routing.rateLimitPolicy != .stop
            } else {
                if let auto = update.threadAuto {
                    config.threadAuto = auto
                    config.routing.mode = auto ? .dynamic : .fixed
                }
                if let auto = update.autoContinueOnReset {
                    config.autoContinueOnReset = auto
                    if auto {
                        if config.routing.rateLimitPolicy == .stop {
                            config.routing.rateLimitPolicy = .failoverThenWait
                        }
                    } else {
                        config.routing.rateLimitPolicy = .stop
                    }
                }
            }
            if let links { config.repositories = links }
            if let only = update.onlyLinkedRepositories { config.onlyLinkedRepositories = only }
            if let archived = update.archived { config.archived = archived }
        }
        if after.name != before.name {
            _ = try mutateRepository(RepositoryIntent(mutation: .rename(repository: project, name: after.name)))
        }
        // Apply coordinator provider/model/effort changes to the live coordinator session.
        let coordinatorSettingsChanged = after.coordinatorProvider != before.coordinatorProvider
            || after.coordinatorProviderID != before.coordinatorProviderID
            || after.coordinatorModel != before.coordinatorModel
            || after.coordinatorEffort != before.coordinatorEffort
        if coordinatorSettingsChanged, let session = after.coordinatorSession {
            let (provider, providerID) = resolveProvider(after.coordinatorProvider, after.coordinatorProviderID)
            agents.applyCoordinatorDefaults(session, provider: provider, providerID: providerID,
                                            model: after.coordinatorModel, effort: after.coordinatorEffort)
        }
        // Propagate auto-continue / rate-limit policy to BOTH the coordinator and all open threads.
        if after.autoContinueOnReset != before.autoContinueOnReset {
            let enabled = after.autoContinueOnReset
            let openSessions = agents.snapshots(project: project)
                .filter { $0.status != .closed }
                .map(\.session)
            let agents = self.agents
            for session in openSessions {
                do {
                    try Self.wait { _ = try await agents.handle(.setAutoResume(session: session, enabled: enabled)) }
                } catch {
                    ServerLog.error("project session \(session) auto-resume not changed: \(error)")
                }
            }
        }
        return try projectStore.snapshot(project)
    }

    private func resetProjectCoordinator(_ project: ProjectId, carrySummary: Bool) throws -> ProjectSnapshot {
        try projectDescriptor(project)
        let config = try projectStore.config(project)
        let oldSession = config.coordinatorSession
        let oldSummary: String? = if carrySummary, let oldSession, let old = agents.snapshot(oldSession) {
            Self.coordinatorCarryoverSummary(old: old, threads: projectThreads(project))
        } else { nil }
        if let oldSession, agents.snapshot(oldSession).map({ $0.status != .closed }) == true {
            let agents = self.agents
            _ = try? Self.wait { _ = try await agents.handle(.stop(session: oldSession, descendants: false)) }
            _ = try? Self.wait { _ = try await agents.handle(.close(session: oldSession)) }
        }
        let (provider, providerID) = resolveProvider(config.coordinatorProvider, config.coordinatorProviderID)
        let start = AgentProjectStart(
            project: project, provider: provider, providerID: providerID,
            model: config.coordinatorModel, effort: config.coordinatorEffort,
            autoResume: config.autoContinueOnReset)
        let agents = self.agents
        try Self.wait { _ = try await agents.start(start) }
        _ = try projectStore.update(project) {
            $0.coordinatorSession = start.session
            $0.coordinatorProvider = provider
            $0.coordinatorProviderID = providerID
        }
        let newPane = Pane(content: .agent(session: start.session, provider: provider))
        let repoTabs = tabs.snapshot().repositories.first { $0.repository == project }?.tabs ?? []
        if let oldPane = repoTabs.first?.panes.first(where: { $0.content.agentSession == oldSession })
            ?? repoTabs.first?.panes.first(where: { if case .agent = $0.content { true } else { false } }) {
            _ = try mutateTabs(TabIntent(mutation: .replacePane(oldPane.id, with: newPane)))
        } else {
            _ = try mutateTabs(TabIntent(mutation: .createTab(repository: project, tab: Tab(pane: newPane), after: nil)))
        }
        if let oldSummary {
            _ = try? Self.wait {
                _ = try await agents.handle(.send(session: start.session, text: oldSummary,
                                                  model: config.coordinatorModel,
                                                  reasoningEffort: config.coordinatorEffort,
                                                  provider: provider, providerID: providerID))
            }
        }
        ServerLog.info("project \(project) coordinator reset to \(start.session)")
        return try projectStore.snapshot(project)
    }

    private static func coordinatorCarryoverSummary(old: AgentChatSnapshot, threads: [ProjectThread]) -> String {
        let lastReply = AgentSessions.latestReply(old).trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = ["You are taking over as a fresh coordinator session for this project. Read `MEMORY.md` and `memory/` for full context."]
        if !lastReply.isEmpty {
            lines.append("Last message from the previous coordinator:\n\n" + AgentSessions.utf8Prefix(lastReply, bytes: 2048))
        }
        let active = threads.filter { !$0.archived }
        if !active.isEmpty {
            let listed = active.prefix(12).map { "- \($0.title) (\($0.id), \($0.status.rawValue))" }.joined(separator: "\n")
            lines.append("Recent threads:\n" + listed)
        }
        lines.append("Acknowledge briefly and wait for the user's next instruction.")
        return lines.joined(separator: "\n\n")
    }

    // MARK: Threads

    private func projectThreads(_ project: ProjectId) -> [ProjectThread] {
        let coordinator = (try? projectStore.config(project))?.coordinatorSession
        return agents.projectThreads(project: project)
            .filter { $0.snapshot.session != coordinator }
            .map { Self.thread($0.snapshot, meta: $0.meta) }
            .sorted { ($0.updatedAt ?? $0.createdAt ?? .distantPast) > ($1.updatedAt ?? $1.createdAt ?? .distantPast) }
    }

    static func thread(_ snapshot: AgentChatSnapshot, meta: AgentProjectThreadMeta? = nil) -> ProjectThread {
        let first = snapshot.items.first { $0.kind == .user && !$0.isProviderTurn }?.text
            .split(whereSeparator: \.isNewline).first.map { String($0.prefix(ProjectConfig.maxName)) }
        let title = [snapshot.providerTitle, first].compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? "Untitled thread"
        let turns = snapshot.turns ?? []
        let started = turns.last?.startedAt
        let updated = turns.last?.completedAt ?? started ?? snapshot.items.compactMap { $0.updatedAt ?? $0.createdAt }.max()
        let created = turns.first?.startedAt ?? snapshot.items.compactMap(\.createdAt).min()
        return ProjectThread(id: snapshot.session, title: title, provider: snapshot.provider,
                             providerID: snapshot.providerID, model: snapshot.model, status: snapshot.status,
                             attention: snapshot.attention?.reason, note: snapshot.statusNote,
                             startedAt: started, updatedAt: updated, createdAt: created, turnCount: turns.count,
                             archived: meta?.archived ?? false, profile: meta?.profile,
                             routingReason: meta?.routingReason, group: meta?.group,
                             lanes: meta?.lanes ?? [], parent: snapshot.parent)
    }

    private func createProjectThread(_ thread: ProjectThreadCreate, caller: SessionId?) throws -> AgentChatSnapshot {
        try projectDescriptor(thread.project)
        let config = try projectStore.config(thread.project)
        for repository in thread.repositories { _ = try catalog.repository(repository) }
        // Honor caller as parent when a project thread delegates a sub-thread; fall back to coordinator.
        let parent: SessionId?
        if let caller, let callerSnap = agents.snapshot(caller),
           agents.projectId(of: caller) == thread.project || callerSnap.repository == thread.project {
            parent = caller
        } else {
            parent = config.coordinatorSession
        }
        let callerKind = parent.flatMap { agents.snapshot($0)?.provider }
        let router = makeModelRouter()
        let routeRequest = ModelRouteRequest(
            project: thread.project, config: config, profile: thread.profile,
            provider: thread.provider, providerID: thread.providerID,
            model: thread.model, effort: thread.effort,
            excludeProviders: thread.excludeProviders ?? [],
            preferDifferentKindFrom: thread.profile == .review ? callerKind : nil)
        let decisionBox = LockedBox<ModelRouteDecision?>(nil)
        try Self.wait {
            decisionBox.set(try await router.route(routeRequest))
        }
        guard let decision = decisionBox.get() else {
            throw ServiceError(.badRequest, "Could not select a provider for this thread.")
        }
        let title = thread.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let notify = thread.notify ?? (thread.group != nil ? .onAllDone : .onEach)
        let lanes = try makeLanes(project: thread.project, config: config, repositories: thread.repositories,
                                  worktree: thread.worktree)
        let start = AgentProjectStart(
            project: thread.project, lanes: lanes,
            provider: decision.provider, providerID: decision.providerID,
            model: decision.model, effort: decision.effort,
            parent: parent, caller: caller, autoResume: config.autoContinueOnReset,
            title: title.flatMap { $0.isEmpty ? nil : $0 },
            profile: decision.profile, routingReason: decision.reason,
            group: thread.group, notify: notify)
        let agents = self.agents
        let prompt = thread.prompt
        let reportCaller: SessionId? = (thread.reportToCoordinator ?? true) ? start.parent : nil
        let result = LockedBox<AgentChatSnapshot?>(nil)
        let began = LockedBox(false)
        do {
            try Self.wait {
                let started = try await agents.start(start)
                began.set(true)
                result.set(try await agents.handle(.send(session: start.session, text: prompt, model: decision.model,
                                                         reasoningEffort: decision.effort, provider: decision.provider,
                                                         providerID: decision.providerID),
                                                   caller: reportCaller == nil ? nil : started.parent))
            }
        } catch {
            // A thread that never started leaves no worktrees behind.
            if !began.get() { for lane in lanes { _ = try? removeLaneWorktree(lane, force: true) } }
            throw error
        }
        projectStore.touched()
        guard let snapshot = result.get() else { throw ServiceError.unknownSession(start.session) }
        return snapshot
    }

    private func compareProjectThreads(project: ProjectId, title: String?, prompt: String,
                                       providers providerNames: [String], group: String?, repositories: [RepositoryId],
                                       worktree: String?, caller: SessionId?) throws -> [ProjectThread] {
        try projectDescriptor(project)
        let groupName = group?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? "compare-\(String(UUID().uuidString.prefix(6)).lowercased())"
        let configured = agentProviders.settings.providers
        var created: [AgentChatSnapshot] = []
        for name in providerNames {
            let resolvedProvider: AgentChatProvider?
            let resolvedID: String?
            if let matched = configured.first(where: { $0.id == name }) {
                resolvedProvider = matched.kind
                resolvedID = matched.id
            } else if let kind = AgentChatProvider(rawValue: name) {
                resolvedProvider = kind
                resolvedID = nil
            } else {
                throw ServiceError(.badRequest, "Unknown provider \(name).")
            }
            let threadTitle = title.map { "\($0) (\(name))" } ?? "Compare (\(name))"
            let snapshot = try createProjectThread(ProjectThreadCreate(
                project: project, title: threadTitle, prompt: prompt,
                provider: resolvedProvider, providerID: resolvedID,
                group: groupName, notify: .onAllDone, repositories: repositories,
                worktree: worktree.map { "\($0)-\(name)" }), caller: caller)
            created.append(snapshot)
        }
        let ids = Set(created.map(\.session))
        return projectThreads(project).filter { ids.contains($0.id) }
    }

    // MARK: Helpers

    /// The provider kind and configuration to run: the one asked for, then the first
    /// enabled one the server has, then Claude.
    func resolveProvider(_ provider: AgentChatProvider?, _ providerID: String?) -> (AgentChatProvider, String?) {
        let configured = agentProviders.settings.providers
        if let provider {
            let matches = providerID.flatMap { id in configured.first { $0.id == id && $0.kind == provider } }
            return (provider, matches?.id)
        }
        if let providerID, let config = configured.first(where: { $0.id == providerID }) {
            return (config.kind, config.id)
        }
        if let config = configured.first(where: \.enabled) { return (config.kind, config.id) }
        return (.claude, nil)
    }

    /// Resolves a rate-limit failover candidate for a conversation belonging to a project whose
    /// routing policy is `.failoverThenWait`.
    func resolveRateLimitFailover(snapshot: AgentChatSnapshot, project: ProjectId?,
                                  profile: ProjectModelProfile?, failedProviders: [String]) async -> ModelRouteDecision? {
        guard let project = project ?? (try? catalog.repository(snapshot.repository)).flatMap({ $0.isProject ? $0.id : nil }),
              let config = try? projectStore.config(project),
              config.routing.rateLimitPolicy == .failoverThenWait else { return nil }
        let current = agentProviders.provider(snapshot.providerID, kind: snapshot.provider)
        let configured = agentProviders.settings.providers
        let failedConfigs = failedProviders.compactMap { id in configured.first { $0.id == id } }
        let router = makeModelRouter()
        return await router.failover(
            project: project, config: config, current: current,
            currentModel: snapshot.model, currentEffort: snapshot.reasoningEffort,
            profile: profile, failedConfigs: failedConfigs)
    }

    /// The catalog's entry for `project`, which must be a project.
    @discardableResult
    private func projectDescriptor(_ project: ProjectId) throws -> RepositoryDescriptor {
        let descriptor = try catalog.repository(project)
        guard descriptor.isProject, projectStore.exists(project) else {
            throw ServiceError(.badRequest, "\(descriptor.name) is not a project")
        }
        return descriptor
    }

    private func userOnly(_ caller: SessionId?, _ action: String) throws {
        guard caller == nil else { throw ServiceError(.unauthorized, "Only the user can \(action).") }
    }

    /// A finished upload's file, which must be in the server's uploads folder.
    private func uploadedFile(_ path: ServerPath) throws -> URL {
        let root = Catalog.canonical(uploads.directory.path)
        let file = Catalog.canonical(path.rawValue)
        guard file.hasPrefix(root + "/") else { throw ServiceError(.badPath, "Only files uploaded to this server can be added") }
        return URL(fileURLWithPath: file)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
