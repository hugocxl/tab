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
            // An agent sees only the project it works in; the user sees them all.
            let projects = catalog.repositories().filter(\.isProject).map(\.id)
                .filter { (try? checkProjectAgent(caller, project: $0, "read it")) != nil }
            return .list(projects.compactMap { try? projectStore.snapshot($0) })
        case .sync(let cursor):
            try userOnly(caller, "follow every project")
            let snapshots = catalog.repositories().filter(\.isProject).compactMap { try? projectStore.snapshot($0.id) }
            let threads = projectThreads(snapshots.map(\.config))
            return .sync(projectSyncLog.sync(since: cursor, projects: snapshots, threads: threads))
        case .read(let project):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "read it")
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
            queuedThreads.remove(project: project)
            return .deleted(project)
        case .listThreads(let project):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "list its threads")
            return .threads(projectThreads(project))
        case .createThread(let thread):
            return .thread(try createProjectThread(thread, caller: caller))
        case .compareThreads(let project, let title, let prompt, let providers, let model, let effort, let group,
                             let notify, let repositories, let worktree, let allowStaleBase):
            return .threads(try compareProjectThreads(
                project: project, title: title, prompt: prompt, providers: providers, model: model, effort: effort,
                group: group, notify: notify, repositories: repositories, worktree: worktree,
                allowStaleBase: allowStaleBase, caller: caller))
        case .startThread(let project, let thread):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "start its threads")
            guard queuedThreads.thread(thread)?.thread.project == project else {
                throw ServiceError(.badRequest, "That thread isn't queued; send it a message instead.")
            }
            guard let snapshot = try startQueuedThread(thread) else { throw ServiceError(.badRequest, "The thread is starting already.") }
            return .thread(snapshot)
        case .deleteThread(let project, let thread, let force):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "delete its threads")
            try deleteProjectThread(project: project, thread: thread, force: force)
            return .threads(projectThreads(project))
        case .threadDiff(let project, let thread):
            try projectDescriptor(project)
            return .diff(try threadDiff(project: project, thread: thread, caller: caller))
        case .sendThread(let project, let thread, let prompt, let profile, let provider, let providerID, let model,
                         let effort, let excludeProviders):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "message its threads")
            return .thread(try sendProjectThread(
                project: project, thread: thread, prompt: prompt, profile: profile, provider: provider,
                providerID: providerID, model: model, effort: effort, excludeProviders: excludeProviders, caller: caller))
        case .archiveThread(let project, let thread, let archived):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "archive its threads")
            if archived {
                try closeThread(thread, in: project)
            } else {
                try agents.setThreadArchived(thread, in: project, archived: false)
                // One whose worktree is gone stays closed, still readable.
                try? reopenThread(thread)
            }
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
        case .openThread(let project, let thread):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "open its threads")
            return .thread(try openProjectThreadLane(project: project, thread: thread))
        case .resetCoordinator(let project, let carrySummary):
            try userOnly(caller, "reset a project's coordinator")
            return .snapshot(try resetProjectCoordinator(project, carrySummary: carrySummary))
        case .readFile(let project, let kind, let name):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "read its files")
            return .fileContent(name: name, data: try projectStore.read(project, kind: kind, name: name))
        case .writeMemory(let project, let name, let content):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "change its memory")
            try projectStore.writeMemory(project, name: name, content: content)
            return .snapshot(try memoryWritten(project, name: name, caller: caller))
        case .appendMemory(let project, let name, let content):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "change its memory")
            try projectStore.appendMemory(project, name: name, content: content)
            return .snapshot(try memoryWritten(project, name: name, caller: caller))
        case .deleteFile(let project, let kind, let name):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "delete its files")
            try projectStore.delete(project, kind: kind, name: name)
            return .snapshot(try projectStore.snapshot(project))
        case .uploadContextFile(let project, let name, let data):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "add files to it")
            try projectStore.addContextFile(project, name: name, data: data)
            return .snapshot(try projectStore.snapshot(project))
        case .importContextUpload(let project, let uploadPath, let name):
            try projectDescriptor(project)
            try checkProjectAgent(caller, project: project, "add files to it")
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
            },
            activeThreadCounts: { [weak agents = self.agents] in agents?.activeThreadCounts() ?? [:] })
    }

    /// The snapshot after an agent or the user changed project memory; an agent's own write to
    /// `MEMORY.md` is remembered so it isn't echoed back to it on its next turn.
    private func memoryWritten(_ project: ProjectId, name: String, caller: SessionId?) throws -> ProjectSnapshot {
        let snapshot = try projectStore.snapshot(project)
        if let caller, name == ProjectFile.mainMemory {
            projectContextTracker.recordMemoryWrite(project: project, session: caller, memory: snapshot.memory)
        }
        return snapshot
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

    /// One part of what a project session is told of its project, with the text a warm session
    /// gets when that part changes.
    struct ProjectContextSection: Sendable {
        var key: String
        var hash: String
        var text: String
        /// The project has nothing in it, so a cold start leaves it out.
        var isEmpty: Bool
    }

    /// The parts of a project's shared context, read from its folder now.
    static func projectContextSections(_ snapshot: ProjectSnapshot, catalog: Catalog?) -> [ProjectContextSection] {
        func section(_ key: String, _ material: String, _ text: String) -> ProjectContextSection {
            ProjectContextSection(key: key, hash: ProjectContextTracker.hash(material), text: text,
                                  isEmpty: material.isEmpty)
        }
        let goal = snapshot.config.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let instructions = snapshot.config.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        let memory = snapshot.memory.trimmingCharacters(in: .whitespacesAndNewlines)
        let memoryFiles = snapshot.memoryFiles.map(\.name)
        let contextFiles = snapshot.contextFiles.map(\.name)
        let linked = linkedRepositories(snapshot.config, catalog: catalog)
        let repositories = AgentContext.linkedRepositoriesText(linked, only: snapshot.config.onlyLinkedRepositories)
        let memoryText: String
        if memory.isEmpty {
            memoryText = "## Project memory (MEMORY.md)\n\n`MEMORY.md` is now empty."
        } else {
            let bounded = AgentContext.boundedMemory(memory, maxBytes: AgentContext.maxInlineMemoryBytes)
            if bounded.truncated {
                memoryText = "## Project memory (MEMORY.md, \(memory.utf8.count) bytes, middle omitted — prune into `memory/`)\n\n\(bounded.text)"
            } else if memory.utf8.count >= AgentContext.memoryWarningBytes {
                memoryText = "## Project memory (MEMORY.md, \(memory.utf8.count) / \(AgentContext.maxInlineMemoryBytes) bytes inline limit)\n\n\(bounded.text)"
            } else {
                memoryText = "## Project memory (MEMORY.md)\n\n\(bounded.text)"
            }
        }
        return [
            section("goal", goal, goal.isEmpty ? "## Project goal\n\nThe project's goal is now empty."
                : "## Project goal\n\n\(goal)"),
            section("instructions", instructions, instructions.isEmpty
                ? "## Project instructions\n\nThe project's instructions are now empty."
                : "## Project instructions\n\n\(instructions)"),
            section("memory", memory, memoryText),
            section("memoryFiles", memoryFiles.joined(separator: "\n"), memoryFiles.isEmpty
                ? "No memory notes are in `memory/` now."
                : "Memory notes in `memory/`: " + memoryFiles.map { "`\($0)`" }.joined(separator: ", ")),
            section("contextFiles", contextFiles.joined(separator: "\n"), contextFiles.isEmpty
                ? "No shared files are in `files/` now."
                : "Shared files in `files/`: " + contextFiles.map { "`\($0)`" }.joined(separator: ", ")),
            section("repositories", repositories ?? "", repositories ?? "The project links no repositories now."),
        ]
    }

    /// Fingerprint + compact reminder of the project's whole shared context, as a session that
    /// starts cold is told it.
    static func projectContextDelta(_ store: ProjectStore, catalog: Catalog? = nil,
                                    project: ProjectId) -> (fingerprint: String, delta: String)? {
        guard let snapshot = try? store.snapshot(project) else { return nil }
        let sections = projectContextSections(snapshot, catalog: catalog)
        return (ProjectContextTracker.fingerprint(sections), ProjectContextTracker.whole(sections))
    }

    /// What a project session should hear of its project before its next turn: on its first call,
    /// everything (its instructions already hold it); later, only the sections that changed since
    /// it last heard, leaving out its own write to `MEMORY.md`. Nil when nothing needs saying.
    static func projectContextDelta(_ store: ProjectStore, catalog: Catalog? = nil, project: ProjectId,
                                    session: SessionId,
                                    tracker: ProjectContextTracker) -> (fingerprint: String, delta: String)? {
        guard let snapshot = try? store.snapshot(project) else { return nil }
        return tracker.update(projectContextSections(snapshot, catalog: catalog), project: project, session: session)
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
        var config = ProjectConfig(
            project: id, name: name, icon: create.icon, description: create.description, instructions: create.instructions,
            coordinatorProvider: create.coordinatorProvider, coordinatorProviderID: create.coordinatorProviderID,
            coordinatorModel: create.coordinatorModel, coordinatorEffort: create.coordinatorEffort,
            coordinatorAutoResetTokens: create.coordinatorAutoResetTokens,
            threadProvider: create.threadProvider, threadProviderID: create.threadProviderID, threadModel: create.threadModel,
            threadEffort: create.threadEffort, routing: create.routing,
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
                                          autoResume: config.autoContinueOnReset)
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
            if update.clearCoordinatorAutoResetTokens {
                config.coordinatorAutoResetTokens = nil
            } else if let tokens = update.coordinatorAutoResetTokens {
                config.coordinatorAutoResetTokens = tokens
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
            if let routing = update.routing { config.routing = routing }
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

    /// Completes an automatic coordinator rollover once the old coordinator's memory flush settles.
    func autoResetProjectCoordinator(project: ProjectId, expectedSession: SessionId, usedTokens: Int) {
        guard let config = try? projectStore.config(project),
              config.coordinatorSession == expectedSession,
              config.coordinatorAutoResetTokens != nil,
              agents.canCompleteCoordinatorRollover(expectedSession) else {
            agents.clearCoordinatorRollover(expectedSession)
            return
        }
        do {
            _ = try resetProjectCoordinator(project, carrySummary: true, autoResetTokens: usedTokens)
        } catch {
            ServerLog.error("project \(project) automatic coordinator reset failed: \(error)")
            agents.clearCoordinatorRollover(
                expectedSession,
                notice: "Automatic coordinator reset couldn't finish: \(error.localizedDescription)")
        }
    }

    private func resetProjectCoordinator(_ project: ProjectId, carrySummary: Bool,
                                         autoResetTokens: Int? = nil) throws -> ProjectSnapshot {
        try projectDescriptor(project)
        let config = try projectStore.config(project)
        let oldSession = config.coordinatorSession
        let oldSummary: String? = if carrySummary, let oldSession, let old = agents.snapshot(oldSession) {
            handover(from: old, project: project, automatic: autoResetTokens != nil)
        } else { nil }
        // The new coordinator starts and takes over the old one's threads before the old one
        // closes, so running threads report to it and it can manage and stop them.
        let (provider, providerID) = resolveProvider(config.coordinatorProvider, config.coordinatorProviderID)
        let start = AgentProjectStart(
            project: project, provider: provider, providerID: providerID,
            model: config.coordinatorModel, effort: config.coordinatorEffort,
            autoResume: config.autoContinueOnReset)
        let agents = self.agents
        try Self.wait { _ = try await agents.start(start) }
        if let autoResetTokens {
            agents.appendNotice(
                start.session,
                text: "Started a fresh coordinator automatically after the previous session reached "
                    + "\(AgentSessions.formatTokenCount(autoResetTokens)) tokens. Memory, files and active threads carried over.")
        }
        _ = try projectStore.update(project) {
            $0.coordinatorSession = start.session
            $0.coordinatorProvider = provider
            $0.coordinatorProviderID = providerID
        }
        if let oldSession {
            for queued in queuedThreads.all where queued.parent == oldSession {
                queuedThreads.update(queued.id) { $0.parent = start.session }
            }
            agents.reparentThreads(in: project, from: oldSession, to: start.session)
            if agents.snapshot(oldSession).map({ $0.status != .closed }) == true {
                _ = try? Self.wait { _ = try await agents.handle(.stop(session: oldSession, descendants: false)) }
                _ = try? Self.wait { _ = try await agents.handle(.close(session: oldSession)) }
            }
            projectContextTracker.forget(oldSession)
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
        // Reports carried over wait for the hand-over message to go first.
        agents.deliverQueuedReports(start.session)
        ServerLog.info("project \(project) coordinator reset to \(start.session)")
        return try projectStore.snapshot(project)
    }

    private func handover(from old: AgentChatSnapshot, project: ProjectId, automatic: Bool) -> String {
        let threads = projectThreads(project)
        let open = threads.filter { Self.isOpen($0) && !$0.lanes.isEmpty }.map { thread in
            (id: thread.id, lanes: thread.lanes.filter { $0.branch != nil && $0.base != nil })
        }
        let git = laneGit
        let lanes = Dictionary(uniqueKeysWithValues: concurrently(open) { ($0.id, git.statuses($0.lanes)) })
        return Self.coordinatorCarryoverSummary(old: old, threads: threads, lanes: lanes, automatic: automatic)
    }

    private static func isOpen(_ thread: ProjectThread) -> Bool { !thread.archived && thread.status != .closed }

    /// What a fresh coordinator is told: the last words of the one before, and where every open
    /// thread stands. `automatic` when Tab replaced it mid-work rather than the user.
    static func coordinatorCarryoverSummary(old: AgentChatSnapshot, threads: [ProjectThread],
                                            lanes: [SessionId: [ProjectLaneStatus]] = [:], automatic: Bool = false) -> String {
        let lastReply = AgentSessions.latestReply(old).trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = [handoverOpening + " Read `MEMORY.md` and the notes in `memory/` it points to."]
        let asked = recentUserMessages(old)
        if !asked.isEmpty {
            parts.append("What the user last wrote to the previous coordinator, oldest first, word for word:\n\n"
                + asked.map { "> " + $0.replacingOccurrences(of: "\n", with: "\n> ") }.joined(separator: "\n\n"))
        }
        if !lastReply.isEmpty {
            parts.append("Last message from the previous coordinator:\n\n" + AgentSessions.utf8Prefix(lastReply, bytes: 4096))
        }
        let open = threads.filter(isOpen)
        func list(_ title: String, _ threads: [ProjectThread]) {
            guard !threads.isEmpty else { return }
            // Far more than a project runs at once; it only bounds the message.
            let lines = threads.prefix(100).map { thread in
                let work = (lanes[thread.id] ?? []).map { status in
                    let state = !status.exists ? "worktree gone" : status.uncommitted > 0 ? "\(status.uncommitted) uncommitted"
                        : status.ahead > 0 ? "\(status.ahead) commits to merge" : "nothing to merge"
                    return "\(status.lane.name): \(state)"
                }
                return "- \(thread.title) (\(thread.id), \(thread.status.rawValue))" + (work.isEmpty ? "" : " — " + work.joined(separator: "; "))
                    + (thread.latest.map { ". Last: " + AgentSessions.utf8Prefix($0, bytes: 200) } ?? "")
            }
            parts.append(title + "\n" + lines.joined(separator: "\n")
                + (threads.count > 100 ? "\n…and \(threads.count - 100) more in `tab thread list`" : ""))
        }
        list("Queued threads; each starts by itself once the ones it follows are done:", open.filter { $0.phase == .queued })
        list("Threads at work; each reports to you when it is done:", open.filter(isAtWork))
        list("Threads at rest. Merge, continue or close each one (`tab thread clean <id>`) unless your notes say it stays:",
             open.filter { !isAtWork($0) && $0.phase != .queued })
        parts.append(automatic
            ? "Tab replaced the previous session mid-work because its context was full. Carry on with the work already under way "
                + "and handle reports as they arrive; start nothing the user hasn't asked for, and don't ask again what they answered."
            : "Acknowledge briefly and wait for the user's next instruction.")
        return parts.joined(separator: "\n\n")
    }

    private static func isAtWork(_ thread: ProjectThread) -> Bool {
        thread.status == .working || thread.status == .waiting || thread.phase == .checking || thread.phase == .merging
    }

    /// The bytes of the user's own words a hand-over carries, in all and of one message.
    static let handoverWordBytes = 8 * 1024
    static let handoverMessageBytes = 2 * 1024

    /// The user's latest messages, oldest first, as many as fit: a summary loses the wording of a decision,
    /// and asking for it again costs the user more than these bytes do.
    static func recentUserMessages(_ snapshot: AgentChatSnapshot) -> [String] {
        var kept: [String] = []
        var bytes = 0
        for item in snapshot.items.reversed() where item.kind == .user && !item.isAutomaticTurn {
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Written by Tab, not the user.
            guard !text.isEmpty, !text.hasPrefix(AgentSessions.flushPromptOpening), !text.hasPrefix(handoverOpening),
                  !text.hasPrefix("<tab-note>") else { continue }
            let clipped = AgentSessions.utf8Prefix(text, bytes: handoverMessageBytes)
            bytes += clipped.utf8.count
            guard bytes <= handoverWordBytes else { break }
            kept.append(clipped.utf8.count < text.utf8.count ? clipped + "…" : clipped)
        }
        return kept.reversed()
    }

    static let handoverOpening = "You are taking over as a fresh coordinator session for this project."

    // MARK: Threads

    private func projectThreads(_ project: ProjectId) -> [ProjectThread] {
        let coordinator = (try? projectStore.config(project))?.coordinatorSession
        return Self.threads(agents.projectThreads(project: project), coordinator: coordinator, queued: queuedThreads.of(project).map(thread))
    }

    /// The threads of each of `projects`, from one look at the server's conversations.
    private func projectThreads(_ projects: [ProjectConfig]) -> [ProjectId: [ProjectThread]] {
        let found = agents.projectThreads(projects: Set(projects.map(\.project)))
        let queued = Dictionary(grouping: queuedThreads.all, by: \.thread.project)
        return Dictionary(projects.map { config in
            (config.project, Self.threads(found[config.project] ?? [], coordinator: config.coordinatorSession,
                                          queued: (queued[config.project] ?? []).map(thread)))
        }, uniquingKeysWith: { _, last in last })
    }

    private static func threads(_ found: [(snapshot: AgentChatSnapshot, meta: AgentProjectThreadMeta)],
                                coordinator: SessionId?, queued: [ProjectThread]) -> [ProjectThread] {
        let started = Set(found.map(\.snapshot.session))
        return (found.filter { $0.snapshot.session != coordinator }.map { thread($0.snapshot, meta: $0.meta) }
            + queued.filter { !started.contains($0.id) })
            .sorted(by: ProjectThread.newestFirst)
    }

    static func thread(_ snapshot: AgentChatSnapshot, meta: AgentProjectThreadMeta? = nil) -> ProjectThread {
        // Conversations grow to thousands of items and every thread is summed up on each read, so
        // the items are only searched for what the conversation doesn't say itself.
        func words(_ text: String?) -> String? {
            text.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let title = words(snapshot.providerTitle)
            ?? words(snapshot.items.first { $0.kind == .user && !$0.isProviderTurn }?.text
                .split(maxSplits: 1, whereSeparator: \.isNewline).first.map { String($0.prefix(ProjectConfig.maxName)) })
            ?? "Untitled thread"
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
                             lanes: meta?.lanes ?? [], parent: snapshot.parent,
                             resolvedModel: snapshot.resolvedModel,
                             latest: meta?.job.map { "Waiting for " + $0 } ?? latest(snapshot),
                             stalledSince: meta?.stalledSince, phase: meta?.phase)
    }

    /// While the agent works, its running step, else its newest step or words since the prompt;
    /// at rest, how its last reply starts.
    static func latest(_ snapshot: AgentChatSnapshot) -> String? {
        let turn = snapshot.items.lazy.reversed().prefix { $0.kind != .user }
        guard snapshot.status == .working || snapshot.status == .waiting else {
            return turn.lazy.filter { $0.kind == .assistant }.compactMap { line($0.text) }.first
        }
        let steps = turn.filter { $0.kind == .assistant || $0.kind == .tool && $0.workContext?.itemType != "reasoning" }
        if let running = steps.first(where: { $0.kind == .tool && !$0.isComplete }) { return step(running) }
        return steps.lazy.compactMap { $0.kind == .tool ? step($0) : line($0.text) }.first
    }

    /// `Editing Pane.swift`, `Running swift test`: a tool call as what the agent is doing.
    private static func step(_ item: AgentChatItem) -> String? {
        guard let tool = item.tool else { return line(item.text) }
        let target = tool.summary
        let file = target.split(separator: "/").last.map(String.init) ?? target
        switch tool.category ?? .other {
        case .command: return line("Running " + target)
        case .read: return line("Reading " + file)
        case .edit: return line("Editing " + file)
        case .search: return line("Searching for " + target)
        case .web: return line("Looking up " + target)
        case .subagent: return line("Agent: " + target)
        default: return line("Using " + (tool.name ?? item.text))
        }
    }

    /// The first line of `text` that says something, without Markdown's marks.
    private static func line(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline).prefix(20) {
            let plain = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "#>-* \t"))
            if !plain.isEmpty { return String(plain.prefix(200)) }
        }
        return nil
    }

    /// A thread routed and ready to start: what it runs, who it reports to.
    struct ThreadPlan {
        var thread: ProjectThreadCreate
        var config: ProjectConfig
        var decision: ModelRouteDecision
        var parent: SessionId?
        /// The conversation its outcome is reported to; nil when it reports to no one.
        var reportTo: SessionId?
    }

    private func createProjectThread(_ thread: ProjectThreadCreate, caller: SessionId?) throws -> AgentChatSnapshot {
        try projectDescriptor(thread.project)
        try checkProjectAgent(caller, project: thread.project, "start its threads")
        let config = try projectStore.config(thread.project)
        if !thread.after.isEmpty { return try queueThread(thread, config: config, caller: caller) }
        let plan = try planThread(thread, config: config, caller: caller)
        let start = try startThread(plan, caller: caller)
        if thread.openLane {
            try openLaneTab(project: thread.project, thread: start.session, provider: plan.decision.provider,
                            lanes: start.lanes)
        }
        let snapshot = try sendFirstPrompt(plan, start: start)
        projectStore.touched()
        return snapshot
    }

    /// Picks the thread's parent and route; makes nothing yet.
    func planThread(_ thread: ProjectThreadCreate, config: ProjectConfig,
                            caller: SessionId?) throws -> ThreadPlan {
        if thread.openLane, thread.worktree == nil, thread.repositories.isEmpty {
            throw ServiceError(.badRequest, "To open a thread in a sidebar tab, give it a worktree with --worktree or a repository with --repo.")
        }
        for repository in thread.repositories { _ = try catalog.repository(repository) }
        let parent: SessionId?
        let reports: Bool
        if let caller {
            // A project agent delegating: its sub-thread reports to it unless told otherwise.
            let inProject = agents.snapshot(caller).map {
                agents.projectId(of: caller) == thread.project || $0.repository == thread.project
            } ?? false
            parent = inProject ? caller : config.coordinatorSession
            reports = thread.reportToCoordinator ?? true
        } else {
            // The user starting a thread: it wakes the coordinator only when asked to.
            reports = thread.reportToCoordinator ?? false
            parent = reports ? config.coordinatorSession : nil
        }
        let callerKind = (caller ?? config.coordinatorSession).flatMap { agents.snapshot($0)?.provider }
        let router = makeModelRouter()
        let request = ModelRouteRequest(
            project: thread.project, config: config, profile: thread.profile,
            provider: thread.provider, providerID: thread.providerID,
            model: thread.model, effort: thread.effort,
            excludeProviders: thread.excludeProviders ?? [],
            preferDifferentKindFrom: thread.profile == .review ? callerKind : nil)
        let decision = try Self.result { try await router.route(request) }
        return ThreadPlan(thread: thread, config: config, decision: decision, parent: parent,
                          reportTo: reports ? parent : nil)
    }

    /// Makes the thread's lane and starts its conversation, idle; a thread that doesn't start
    /// leaves no worktrees behind.
    private func startThread(_ plan: ThreadPlan, caller: SessionId?) throws -> AgentProjectStart {
        try startThread(plan, lanes: try makeLanes(plan, caller: caller), caller: caller)
    }

    /// The user knows their repositories and starts from a base as it is; an agent is told when it is old.
    func makeLanes(_ plan: ThreadPlan, caller: SessionId?) throws -> [ProjectLane] {
        try makeLanes(project: plan.thread.project, config: plan.config, repositories: plan.thread.repositories,
                      worktree: plan.thread.worktree, refusesStaleBase: caller != nil && !plan.thread.allowStaleBase)
    }

    func startThread(_ plan: ThreadPlan, lanes: [ProjectLane], caller: SessionId?, session: SessionId = SessionId()) throws -> AgentProjectStart {
        let thread = plan.thread
        let title = thread.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = AgentProjectStart(
            session: session, project: thread.project, lanes: lanes,
            provider: plan.decision.provider, providerID: plan.decision.providerID,
            model: plan.decision.model, effort: plan.decision.effort,
            parent: plan.parent, caller: caller, autoResume: plan.config.autoContinueOnReset,
            title: title.flatMap { $0.isEmpty ? nil : $0 },
            profile: plan.decision.profile, routingReason: plan.decision.reason,
            group: thread.group, groupSize: thread.groupSize,
            notify: thread.notify ?? (thread.group != nil ? .onAllDone : .onEach),
            flow: thread.check != nil || thread.mergesWhenDone ? ThreadFlow(check: thread.check, merges: thread.mergesWhenDone) : nil)
        let agents = self.agents
        do {
            try Self.wait { _ = try await agents.start(start) }
        } catch {
            for lane in lanes { _ = try? removeLaneWorktree(lane, force: true) }
            throw error
        }
        return start
    }

    /// Sends a started thread its task, reported back to its parent when it reports.
    func sendFirstPrompt(_ plan: ThreadPlan, start: AgentProjectStart) throws -> AgentChatSnapshot {
        let agents = self.agents
        let decision = plan.decision
        let prompt = plan.thread.prompt
        // The parent only counts while it is open; `start` drops a closed one.
        let reportTo = plan.reportTo.flatMap { _ in agents.snapshot(start.session)?.parent }
        return try Self.result {
            try await agents.handle(.send(session: start.session, text: prompt, model: decision.model,
                                          reasoningEffort: decision.effort, provider: decision.provider,
                                          providerID: decision.providerID),
                                    caller: reportTo)
        }
    }

    /// Starts one thread per provider in one fan-in group: every provider and lane name is
    /// checked and every thread started before any gets its task, or nothing is left behind.
    private func compareProjectThreads(project: ProjectId, title: String?, prompt: String,
                                       providers providerNames: [String], model: String?, effort: AgentReasoningEffort?,
                                       group: String?, notify: ProjectThreadNotify?, repositories: [RepositoryId],
                                       worktree: String?, allowStaleBase: Bool, caller: SessionId?) throws -> [ProjectThread] {
        try projectDescriptor(project)
        try checkProjectAgent(caller, project: project, "start its threads")
        let config = try projectStore.config(project)
        let groupName = group?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? "compare-\(String(UUID().uuidString.prefix(6)).lowercased())"
        let configured = agentProviders.settings.providers
        var threads: [ProjectThreadCreate] = []
        for name in providerNames {
            let resolved: (AgentChatProvider, String?)
            if let matched = configured.first(where: { $0.id == name }) {
                resolved = (matched.kind, matched.id)
            } else if let kind = AgentChatProvider(rawValue: name) {
                resolved = (kind, nil)
            } else {
                throw ServiceError(.badRequest, "Unknown provider \(name).")
            }
            let lane = worktree.map { "\($0)-\(name)" }
            if let lane, (try? ProjectLane.validateBranch(lane)) == nil {
                throw ServiceError(.badRequest, "\(lane) can't be a branch name.")
            }
            threads.append(ProjectThreadCreate(
                project: project, title: title.map { "\($0) (\(name))" } ?? "Compare (\(name))", prompt: prompt,
                provider: resolved.0, providerID: resolved.1, model: model, effort: effort,
                group: groupName, groupSize: providerNames.count, notify: notify ?? .onAllDone,
                repositories: repositories, worktree: lane, allowStaleBase: allowStaleBase))
        }
        // Routing makes nothing, so every provider is checked before any worktree or thread.
        let plans = try threads.map { try planThread($0, config: config, caller: caller) }
        // Their worktrees are made, and set up, at once.
        let lanes = concurrently(plans) { plan in Result { try self.makeLanes(plan, caller: caller) } }
        var started: [AgentProjectStart] = []
        do {
            let made = try lanes.map { try $0.get() }
            for (plan, lanes) in zip(plans, made) { started.append(try startThread(plan, lanes: lanes, caller: caller)) }
        } catch {
            let agents = self.agents
            for start in started { _ = try? Self.wait { try await agents.closeAndDelete(start.session) } }
            // The one that didn't start already took its own back.
            for case .success(let made) in lanes {
                for lane in made { _ = try? removeLaneWorktree(lane, force: true) }
            }
            throw error
        }
        for (plan, start) in zip(plans, started) { _ = try sendFirstPrompt(plan, start: start) }
        projectStore.touched()
        let ids = Set(started.map(\.session))
        return projectThreads(project).filter { ids.contains($0.id) }
    }

    /// Stops a thread, removes the worktrees the project made for it and deletes its conversation.
    /// Without `force`, refuses while it runs or before removing anything a lane would lose.
    private func deleteProjectThread(project: ProjectId, thread: SessionId, force: Bool) throws {
        if let queued = queuedThreads.thread(thread), queued.thread.project == project {
            guard queuedThreads.remove(thread) != nil else { throw ServiceError(.badRequest, "The thread is starting; try again shortly.") }
            if let group = queued.thread.group { agents.leaveGroup(group, under: queued.parent) }
            advanceQueuedThreads()
            projectStore.touched()
            return
        }
        let lanes = try agents.threadLanes(thread, in: project)
        if thread == (try projectStore.config(project)).coordinatorSession {
            throw ServiceError(.badRequest, "That is the project's coordinator; reset it instead.")
        }
        if let snapshot = agents.snapshot(thread), snapshot.status == .working || snapshot.status == .waiting, !force {
            throw ServiceError(.badRequest, "The thread is still at work; stop it first, or pass force.")
        }
        // Lanes first, so unmerged or uncommitted work refuses before the conversation is gone.
        if lanes.contains(where: \.owned) {
            _ = try cleanLanes(lanes, excluding: thread, in: project, force: force)
        }
        let agents = self.agents
        try Self.wait { try await agents.closeAndDelete(thread) }
        projectContextTracker.forget(thread)
        laneDriftNotes.forget(thread)
        advanceQueuedThreads()
        for repository in Set(lanes.filter(\.owned).map(\.repository)) { broadcast(.gitChanged(repository: repository)) }
        projectStore.touched()
    }

    /// Puts a finished thread away: archived, and its conversation closed so it no longer counts
    /// as open. It stays readable, and unarchiving or messaging it opens it again. One still at
    /// work is only hidden.
    func closeThread(_ thread: SessionId, in project: ProjectId) throws {
        try agents.setThreadArchived(thread, in: project, archived: true)
        guard let snapshot = agents.snapshot(thread), snapshot.status == .idle || snapshot.status == .failed,
              !agents.hasJobs(thread) else { return }
        let agents = self.agents
        try Self.wait { _ = try await agents.handle(.close(session: thread)) }
    }

    /// Opens a closed thread again; refuses when the folder it works in is gone.
    private func reopenThread(_ thread: SessionId) throws {
        try agents.queue.sync {
            guard let entry = agents.entries[thread] else { throw ServiceError.unknownSession(thread) }
            guard FileManager.default.fileExists(atPath: entry.directory) else {
                throw ServiceError(.badPath, "This thread's folder is gone: \(entry.directory). Start a new thread for more work.")
            }
            _ = try agents.reopen(thread)
        }
    }

    /// Opens an existing lane thread in its worktree's sidebar tab on the server.
    private func openProjectThreadLane(project: ProjectId, thread: SessionId) throws -> AgentChatSnapshot {
        let lanes = try agents.threadLanes(thread, in: project)
        if thread == (try projectStore.config(project)).coordinatorSession {
            throw ServiceError(.badRequest, "That is the project's coordinator, not one of its threads.")
        }
        guard let snapshot = agents.snapshot(thread) else { throw ServiceError.unknownSession(thread) }
        guard snapshot.status != .closed else { throw ServiceError(.badRequest, "That thread is closed.") }
        try openLaneTab(project: project, thread: thread, provider: snapshot.provider, lanes: lanes)
        return snapshot
    }

    /// Sends a thread of `project` a follow-up; a profile, provider or exclusion reroutes it first.
    private func sendProjectThread(project: ProjectId, thread: SessionId, prompt: String,
                                   profile: ProjectModelProfile?, provider: AgentChatProvider?, providerID: String?,
                                   model: String?, effort: AgentReasoningEffort?, excludeProviders: [String]?,
                                   caller: SessionId?) throws -> AgentChatSnapshot {
        if queuedThreads.thread(thread) != nil {
            throw ServiceError(.badRequest, "That thread hasn't started. Start it now with `tab thread start \(thread)`, or delete it and queue another.")
        }
        let request = try followUpRequest(project: project, thread: thread, prompt: prompt, profile: profile,
                                          provider: provider, providerID: providerID, model: model, effort: effort,
                                          excludeProviders: excludeProviders, caller: caller)
        let agents = self.agents
        // A closed thread goes on where it left off, as long as its folder is still there.
        if agents.snapshot(thread)?.status == .closed {
            try reopenThread(thread)
            try agents.setThreadArchived(thread, in: project, archived: false)
        }
        noteLaneDrift(thread)
        let snapshot = try Self.result { try await agents.handle(request, caller: caller) }
        projectStore.touched()
        return snapshot
    }

    /// The message a thread of `project` is sent: rerouted when a profile, provider or exclusion
    /// is given, else on its current provider with its current model and effort unless overridden.
    func followUpRequest(project: ProjectId, thread: SessionId, prompt: String, profile: ProjectModelProfile?,
                         provider: AgentChatProvider?, providerID: String?, model: String?,
                         effort: AgentReasoningEffort?, excludeProviders: [String]?,
                         caller: SessionId?) throws -> AgentChatRequest {
        _ = try agents.threadLanes(thread, in: project)
        let config = try projectStore.config(project)
        if thread == config.coordinatorSession {
            throw ServiceError(.badRequest, "That is the project's coordinator, not one of its threads.")
        }
        guard let current = agents.snapshot(thread) else { throw ServiceError.unknownSession(thread) }
        guard profile != nil || provider != nil || providerID != nil || excludeProviders != nil else {
            return .send(session: thread, text: prompt, model: model ?? current.model,
                         reasoningEffort: effort ?? current.reasoningEffort)
        }
        let callerKind = (caller ?? current.parent).flatMap { agents.snapshot($0)?.provider }
        let router = makeModelRouter()
        let route = ModelRouteRequest(
            project: project, config: config, profile: profile, provider: provider, providerID: providerID,
            model: model, effort: effort, excludeProviders: excludeProviders ?? [],
            preferDifferentKindFrom: profile == .review ? callerKind : nil)
        let decision = try Self.result { try await router.route(route) }
        return .send(session: thread, text: prompt, model: decision.model, reasoningEffort: decision.effort,
                     provider: decision.provider, providerID: decision.providerID)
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

/// What each project session was last told of its project, section by section, so a warm
/// session hears only what changed, and not its own write to `MEMORY.md` echoed back.
final class ProjectContextTracker: @unchecked Sendable {
    private let lock = NSLock()
    /// Per session, the hash of each section it last heard.
    private var delivered: [SessionId: [String: String]] = [:]
    /// Per session, how many deltas it was given, so each one has a fingerprint of its own.
    private var deliveries: [SessionId: Int] = [:]
    /// Per project, the agent that last wrote `MEMORY.md` and what it left there.
    private var memoryWriters: [ProjectId: (session: SessionId, memoryHash: String)] = [:]

    init() {}

    /// Records that `session` wrote `MEMORY.md`, which now reads `memory`.
    func recordMemoryWrite(project: ProjectId, session: SessionId, memory: String) {
        let hash = Self.hash(memory.trimmingCharacters(in: .whitespacesAndNewlines))
        lock.withLock { memoryWriters[project] = (session, hash) }
    }

    func forget(_ session: SessionId) {
        lock.withLock {
            delivered[session] = nil
            deliveries[session] = nil
        }
    }

    /// The fingerprint and text to tell `session` of `sections`: all of them the first time, then
    /// only those that changed; nil when nothing changed but its own memory write.
    func update(_ sections: [Server.ProjectContextSection], project: ProjectId,
                session: SessionId) -> (fingerprint: String, delta: String)? {
        let fingerprint = Self.fingerprint(sections)
        let current = Dictionary(sections.map { ($0.key, $0.hash) }, uniquingKeysWith: { a, _ in a })
        return lock.withLock { () -> (fingerprint: String, delta: String)? in
            guard let previous = delivered[session] else {
                delivered[session] = current
                return (fingerprint, Self.whole(sections))
            }
            delivered[session] = current
            var changed = sections.filter { previous[$0.key] != $0.hash }
            if let writer = memoryWriters[project], writer.session == session,
               writer.memoryHash == current["memory"] {
                changed.removeAll { $0.key == "memory" }
            }
            guard !changed.isEmpty else { return nil }
            let count = (deliveries[session] ?? 0) + 1
            deliveries[session] = count
            return ("\(fingerprint)-\(count)", Self.wrap(changed.map(\.text)))
        }
    }

    /// Every section with something in it, as a session starting cold hears them.
    static func whole(_ sections: [Server.ProjectContextSection]) -> String {
        wrap(sections.filter { !$0.isEmpty }.map(\.text))
    }

    static func wrap(_ parts: [String]) -> String {
        (["<project-context-updated>"] + parts + ["</project-context-updated>"]).joined(separator: "\n\n")
    }

    static func fingerprint(_ sections: [Server.ProjectContextSection]) -> String {
        hash(sections.map(\.hash).joined(separator: "\0"))
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
