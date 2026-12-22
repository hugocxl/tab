import Foundation
import Observation
import os
import TabConnection
import TabProtocol

/// One agent pane's conversation. The server runs the agent and sends whole
/// snapshots: this reads the newest one when the server says the chat
/// changed, at most one read at a time, and never goes back to an older one.
///
/// It also keeps the pane's draft, saved as it changes, so text, files and
/// answers outlive the app, and a prompt resubmitted after a lost connection
/// keeps its id and isn't taken twice.
@MainActor
@Observable
public final class AgentChatController {
    public nonisolated let session: SessionId
    public private(set) var repository: RepositoryId
    public private(set) var provider: AgentChatProvider
    public private(set) var snapshot: AgentChatSnapshot?
    /// The Mac's providers and what their last checks found; nil before the first read.
    public private(set) var providersState: AgentProvidersState?
    /// Each provider's models by its ID, as its CLI on the Mac reports them.
    public private(set) var models: [String: [AgentModelDescriptor]] = [:]
    /// The provider and model the next message goes to; nil model is the provider's default.
    public private(set) var selection: AgentSelection
    public private(set) var effort: AgentReasoningEffort?
    /// A command is on its way; sending again waits for it.
    public private(set) var busy = false
    /// A message is on its way and the server hasn't taken it yet.
    public private(set) var submitting = false
    public private(set) var error: String?
    /// A sent message waits for the Mac to be back; `error` then says so, and isn't a failure.
    public private(set) var waitingToSend = false
    /// Changes when the draft changes other than by typing, such as when it's
    /// restored or a sent message leaves it; the composer then reloads it.
    public private(set) var draftGeneration = 0
    /// The saved draft has been read, so the composer may edit it.
    public private(set) var draftRestored = false
    /// `snapshot` with the earlier messages loaded from the server's archive above its own.
    public private(set) var transcript: AgentChatSnapshot?
    /// How many older messages the conversation no longer holds and haven't been loaded.
    public private(set) var earlierHidden = 0
    /// A page of earlier messages is on its way.
    public private(set) var loadingEarlier = false

    @ObservationIgnored public private(set) var draft = AgentDraft()
    /// The provider the pane was opened for, which its first snapshot takes on.
    @ObservationIgnored var openingProvider: AgentProviderConfig?
    @ObservationIgnored private weak var server: ServerModel?
    @ObservationIgnored private let drafts: AgentDraftStore?
    @ObservationIgnored private var draftRevision: UInt64 = 0
    @ObservationIgnored private var draftSave: Task<Void, Never>?
    @ObservationIgnored private var created = false
    @ObservationIgnored private var reading = false
    @ObservationIgnored private var readAgain = false
    @ObservationIgnored private var wanted = false
    @ObservationIgnored private var needsAuthoritativeSnapshot = false
    @ObservationIgnored private var connectionGeneration: UInt64 = 0
    /// Providers whose models are being read, so a reconnect doesn't ask twice.
    @ObservationIgnored private var loadingModels: Set<String> = []
    @ObservationIgnored private var timeline = AgentEarlierTimeline()
    /// The revision last marked seen, so it's sent once.
    @ObservationIgnored private var seenRevision: UInt64?
    /// Skills and commands by provider kind, and the repository's files, read once each.
    @ObservationIgnored private var composerContexts: [AgentChatProvider: AgentComposerContextReply] = [:]
    @ObservationIgnored private var files: [String]?
    /// A message the connection dropped under, sent again as it was once the server is back.
    @ObservationIgnored private var interrupted: Submission? {
        didSet { if waitingToSend != (interrupted != nil) { waitingToSend = interrupted != nil } }
    }
    static let waitingMessage = "Reconnecting to the Mac. Your message will send as soon as it's back."
    @ObservationIgnored private static let log = Logger(subsystem: "com.hugocxl.tab", category: "agent")

    init(session: SessionId, repository: RepositoryId, provider: AgentChatProvider, server: ServerModel?,
         drafts: AgentDraftStore?, providers: AgentProvidersState? = nil) {
        self.session = session
        self.repository = repository
        self.provider = provider
        self.server = server
        self.drafts = drafts
        providersState = providers
        selection = AgentSelection(provider: provider)
        restoreDraft()
    }

    /// The provider stays open to change until the conversation starts.
    public var canChangeProvider: Bool { snapshot?.providerSession == nil }

    // MARK: Providers

    /// The providers the model picker lists, as the Mac's model menu does: the ones
    /// turned on in its Settings › Agents, each account its own, and the conversation's
    /// own once it has started. Before the first read, every kind.
    public var providers: [AgentProviderConfig] {
        guard let providersState else {
            return AgentChatProvider.allCases.map { AgentProviderConfig(id: $0.rawValue, kind: $0) }
        }
        return providersState.settings.providers.filter { $0.enabled || (!canChangeProvider && $0.id == conversationProviderKey) }
    }

    /// The provider the next message goes to, as the Mac has it set up; its kind's
    /// built-in one when the Mac doesn't list it.
    public var selectedProvider: AgentProviderConfig { provider(selection.providerKey, kind: selection.provider) }

    private func provider(_ key: String, kind: AgentChatProvider) -> AgentProviderConfig {
        providersState?.settings.providers.first { $0.id == key && $0.kind == kind } ?? AgentProviderConfig(id: key, kind: kind)
    }

    /// Why `provider` can't start a conversation now, as the Mac's last check found.
    public func unavailability(_ provider: AgentProviderConfig) -> AgentProviderUnavailability? {
        AgentProviderUnavailability(provider, health: providersState?.health(provider.id), computer: server?.server.name)
    }

    /// How `provider` is signed in, such as "Claude Max subscription", when its CLI says.
    public func account(_ provider: AgentProviderConfig) -> String? {
        guard let account = providersState?.health(provider.id)?.account?.trimmingCharacters(in: .whitespacesAndNewlines),
              !account.isEmpty else { return nil }
        return account
    }

    /// The ID of the provider the conversation runs, a built-in one's being its kind's name.
    private var conversationProviderKey: String? {
        snapshot.map { $0.providerID ?? $0.provider.rawValue }
    }

    /// Whether `provider` can take the next message: any until the conversation starts,
    /// then only the one it runs.
    public func canSelect(_ provider: AgentProviderConfig) -> Bool {
        canChangeProvider || provider.id == conversationProviderKey
    }

    /// The Mac's providers changed, or were read for the first time.
    func providersChanged(_ state: AgentProvidersState) {
        guard state != providersState else { return }
        providersState = state
        reconcileSelection()
        if wanted { loadModels() }
    }

    /// Reads the Mac's providers again, as when the picker opens: the Mac then checks
    /// sign-ins that have gone stale.
    public func refreshProviders() {
        server?.refreshAgentProviders()
        loadModels()
    }

    /// Moves a conversation that hasn't started off a provider the user hasn't added or
    /// has turned off, such as the built-in one a new pane starts on, to one of its kind
    /// they have, so the picker shows its models and the first message runs on an
    /// account they chose.
    private func reconcileSelection() {
        guard let all = providersState?.settings.providers, !all.isEmpty, snapshot != nil, canChangeProvider,
              !all.contains(where: { $0.id == selection.providerKey && $0.enabled }),
              let preferred = all.first(where: { $0.enabled && $0.kind == selection.provider })
                  ?? all.first(where: \.enabled) else { return }
        let sameKind = preferred.kind == selection.provider
        selection = AgentSelection(provider: preferred.kind, providerID: preferred.id, model: sameKind ? selection.model : nil)
        if !sameKind { effort = nil }
    }

    /// The model the next message uses: the chosen one, the conversation's, or the default.
    public var effectiveModel: String? {
        selection.model ?? (selection.providerKey == conversationProviderKey ? snapshot?.resolvedModel ?? snapshot?.model : nil)
            ?? models[selection.providerKey]?.first(where: \.isDefault)?.id
    }

    public var selectedModel: AgentModelDescriptor? {
        models[selection.providerKey]?.first { $0.id == effectiveModel }
    }

    public var status: AgentChatStatus { snapshot?.status ?? .idle }
    public var items: [AgentChatItem] { snapshot?.items ?? [] }
    public var isRunning: Bool { status == .working || status == .waiting }
    public var planMode: Bool { snapshot?.planMode == true }
    public var queuedPrompts: [AgentQueuedPrompt] { snapshot?.queuedPrompts ?? [] }
    public var queuePaused: Bool { snapshot?.queuePaused == true }
    /// Agents the conversation's agent started that are still running.
    public var runningSubagents: [AgentSubagent] { (snapshot?.subagents ?? []).filter { $0.status == .running } }

    /// Closing the pane would stop work: a turn, queued prompts or agents
    /// running in the background.
    public var closingStopsWork: Bool { isBusy || !runningSubagents.isEmpty }

    /// Queued prompts will go on their own once the agent is free.
    public var hasActiveQueue: Bool { !queuePaused && !queuedPrompts.isEmpty }

    /// Something is happening that Stop can end: a message on its way, a
    /// turn, or prompts waiting their turn.
    public var isBusy: Bool { submitting || isRunning || hasActiveQueue }

    /// The question the agent is waiting on, answered in its form above the composer.
    public var pendingQuestion: AgentChatItem? {
        items.first { $0.questionnaire != nil && !$0.isComplete }
    }

    /// Nothing sent, queued or running yet.
    public var isEmptyConversation: Bool {
        (snapshot?.items.isEmpty ?? true) && queuedPrompts.isEmpty && !submitting && !isRunning
    }

    /// A message can be sent now, or queued behind the running turn.
    public var canSend: Bool {
        snapshot != nil && status != .closed && draftRestored
    }

    /// Starts following the chat: creates it on the server if it's new.
    public func open() {
        wanted = true
        refresh()
        loadModels()
    }

    public func close() {
        wanted = false
        saveDraft(immediately: true)
    }

    func connectionLost() {
        connectionGeneration &+= 1
        needsAuthoritativeSnapshot = true
    }

    func connectionRestored(_ client: ServerClient) {
        connectionGeneration &+= 1
        needsAuthoritativeSnapshot = true
        resendInterrupted()
        guard wanted else { return }
        refresh()
        // A pane opened while the Mac was out of reach has no models yet.
        loadModels()
    }

    /// A message is on its way, or waits to go again on a working connection.
    var hasWorkInFlight: Bool { submitting || interrupted != nil }

    /// Sends again the message a lost connection interrupted, if any.
    func resendInterrupted() {
        guard let interrupted, !busy else { return }
        self.interrupted = nil
        if error == Self.waitingMessage { error = nil }
        submit(interrupted)
    }

    func changed(revision: UInt64) {
        guard wanted, needsAuthoritativeSnapshot || revision > (snapshot?.revision ?? 0) else { return }
        refresh()
    }

    private func refresh() {
        guard !reading else {
            readAgain = true
            return
        }
        guard server?.client != nil else { return }
        reading = true
        Task {
            defer { reading = false }
            repeat {
                readAgain = false
                guard let client = server?.client else { return }
                let generation = connectionGeneration
                do {
                    let next: AgentChatSnapshot
                    if let delta = await readSince(client: client, generation: generation) {
                        next = delta
                    } else if created {
                        next = try await client.agentChat(.read(session: session))
                    } else {
                        do {
                            next = try await client.agentChat(.create(session: session, repository: repository, provider: provider))
                        } catch {
                            // The server refuses to create a conversation it already runs in
                            // another repository (such as a worktree); read that one instead.
                            guard let existing = try? await client.agentChat(.read(session: session)),
                                  existing.session == session else { throw error }
                            next = existing
                        }
                    }
                    guard generation == connectionGeneration else { continue }
                    created = true
                    accept(next, authoritative: true)
                } catch let failure as ClientError {
                    guard generation == connectionGeneration else { continue }
                    // A lost connection reads again once it's back.
                    if !failure.isConnectionLoss { error = failure.description }
                    if !readAgain { return }
                } catch {
                    if !readAgain { return }
                }
            } while readAgain
        }
    }

    private func readSince(client: ServerClient, generation: UInt64) async -> AgentChatSnapshot? {
        guard created, !needsAuthoritativeSnapshot, let base = snapshot else { return nil }
        guard let reply = try? await client.agentConversation(.readSince(session: session, revision: base.revision)),
              generation == connectionGeneration,
              case .delta(let delta) = reply,
              let applied = delta.applied(to: base),
              (try? applied.validate()) != nil else { return nil }
        return applied
    }

    func accept(_ next: AgentChatSnapshot, authoritative: Bool = false) {
        guard next.session == session else { return }
        if needsAuthoritativeSnapshot {
            guard authoritative else { return }
            needsAuthoritativeSnapshot = false
        } else {
            guard next.revision >= (snapshot?.revision ?? 0) else { return }
        }
        let first = snapshot == nil
        snapshot = next
        refreshTranscript()
        repository = next.repository
        provider = next.provider
        // The conversation's own provider and model win, unless this pane chose others for its first message.
        if first || !canChangeProvider {
            selection = AgentSelection(provider: next.provider, providerID: next.providerID, model: next.model)
            effort = next.reasoningEffort
        }
        // A pane opened for one of the Mac's providers, such as from a New Pane menu, starts on it.
        if first, let opening = openingProvider {
            openingProvider = nil
            if canChangeProvider { selection = AgentSelection(provider: opening.kind, providerID: opening.id) }
        }
        reconcileSelection()
        error = nil
        forgetAnsweredQuestions()
    }

    private func refreshTranscript() {
        guard let snapshot else { return }
        transcript = timeline.observe(snapshot)
        if earlierHidden != timeline.hidden { earlierHidden = timeline.hidden }
    }

    // MARK: Earlier messages

    /// Reads the page of archived messages before the oldest one shown.
    public func loadEarlier() {
        Task { _ = await readEarlier() }
    }

    /// Reads earlier pages until `id` is shown, or the archive's start; returns whether it is.
    public func loadEarlier(until id: String) async -> Bool {
        var pages = 0
        while !timeline.holds(id), timeline.canLoadMore, pages < 50 {
            guard await readEarlier() else { return false }
            pages += 1
        }
        return timeline.holds(id)
    }

    private func readEarlier() async -> Bool {
        guard !loadingEarlier, timeline.canLoadMore, let client = server?.client, let snapshot else { return false }
        loadingEarlier = true
        defer { loadingEarlier = false }
        let before = timeline.cursor
        do {
            let reply = try await client.agentConversation(.earlier(session: session, before: before, limit: 50))
            guard case .earlier(let page) = reply, timeline.accept(page, before: before, resetID: snapshot.resetID) else {
                return false
            }
            refreshTranscript()
            return true
        } catch let failure as ClientError {
            error = failure.description
            return false
        } catch {
            return false
        }
    }

    // MARK: Seen

    /// The person read the conversation here: a finished or failed turn stops wanting
    /// them on the Mac too. Questions and approvals keep theirs until answered.
    public func markSeen() {
        guard wanted, let snapshot, let attention = snapshot.attention, !attention.waitsForAnswer,
              seenRevision.map({ $0 < snapshot.revision }) ?? true, let client = server?.client else { return }
        seenRevision = snapshot.revision
        let request = AgentConversationRequest.markSeen(session: session, revision: snapshot.revision)
        Task {
            guard case .snapshot(let next)? = try? await client.agentConversation(request) else { return }
            accept(next)
        }
    }

    private func loadModels() {
        guard let client = server?.client else { return }
        for provider in providers where models[provider.id] == nil && !loadingModels.contains(provider.id) {
            let request = AgentModelCatalogRequest(repository: repository, provider: provider.kind, forceRefresh: false,
                                                   providerID: provider.isBuiltIn ? nil : provider.id)
            let key = provider.id
            loadingModels.insert(key)
            Task {
                defer { loadingModels.remove(key) }
                guard let reply = try? await client.agentModelCatalog(request) else { return }
                models[key] = reply.models
            }
        }
    }

    /// One page of the files a turn changed, or one file's diff when `path` is set.
    public func checkpoint(_ checkpoint: String, path: String? = nil, offset: Int = 0) async throws -> AgentCheckpointReply {
        guard let client = server?.client else { throw ClientError.disconnected }
        return try await client.agentCheckpoint(AgentCheckpointRequest(session: session, checkpoint: checkpoint, path: path,
                                                                       offset: offset))
    }

    /// Conversations Claude Code and Codex saved for this repository's folder outside Tab.
    public func savedConversations() async throws -> AgentHistoryReply {
        guard let client = server?.client else { throw ClientError.disconnected }
        return try await client.agentHistory(AgentHistoryRequest(repository: repository))
    }

    /// Whether this pane can take over a saved conversation: nothing has been said in it.
    public var isUnused: Bool {
        created && !submitting && !busy && snapshot.map {
            $0.items.isEmpty && $0.providerSession == nil && $0.status == .idle
        } == true
    }

    /// Continues `entry`: in this pane when it's unused, which then returns nil;
    /// otherwise as a new conversation, which the caller opens beside it.
    public func continueConversation(_ entry: AgentHistoryEntry) async throws -> AgentChatSnapshot? {
        guard let client = server?.client else { throw ClientError.disconnected }
        let target = isUnused ? session : SessionId()
        let reply = try await client.importAgentHistory(AgentHistoryImport(session: target, repository: repository,
                                                                           provider: entry.provider,
                                                                           providerSession: entry.providerSession,
                                                                           providerID: entry.providerID))
        guard reply.session == session else { return reply }
        accept(reply)
        return nil
    }

    /// The bytes of a file sent with a message, for showing its image.
    public func attachment(item: String, id: String) async throws -> AgentChatAttachment {
        guard let client = server?.client else { throw ClientError.disconnected }
        let request = AgentAttachmentRequest(session: session, item: item, attachment: id)
        return try await client.agentAttachment(request).attachment
    }

    // MARK: Conversation

    private func connectedClient() throws -> ServerClient {
        guard let client = server?.client else { throw ClientError.disconnected }
        return client
    }

    /// Takes the snapshot a conversation request answered with, if it carries one.
    private func acceptReply(_ reply: AgentConversationReply) {
        switch reply {
        case .snapshot(let next), .conversation(let next): accept(next)
        case .rewound(let rewound): if let next = rewound.snapshot { accept(next) }
        default: break
        }
    }

    /// A new conversation that starts with everything said so far, or, with `item`, only
    /// what came before that sent message. The caller opens it beside this pane.
    public func fork(at item: String? = nil) async throws -> AgentChatSnapshot {
        let client = try connectedClient()
        let target = SessionId()
        guard let item else { return try await client.agentChat(.fork(session: target, from: session)) }
        guard case .forked(let snapshot) = try await client.agentConversation(.fork(session: target, from: session,
                                                                                  repository: nil, at: item)) else {
            throw AgentConversationFailure.unexpectedReply
        }
        return snapshot
    }

    /// Edit from Here: the conversation goes back to before `item`, which returns to the
    /// draft with its files, ahead of what's typed. Throws `AgentFileConflict` when files
    /// changed since stop it, and then nothing changed.
    public func rewind(to item: AgentChatItem, restoreFiles: Bool, force: Bool = false) async throws {
        let client = try connectedClient()
        guard let snapshot else { throw ClientError.disconnected }
        // Read before the message leaves the conversation.
        var files: [AgentChatAttachment] = []
        for descriptor in item.attachments ?? [] {
            if let file = try? await attachment(item: item.id, id: descriptor.id) { files.append(file) }
        }
        let reply = try await client.agentConversation(.rewind(session: session, at: item.id, archive: SessionId(),
                                                               revision: snapshot.revision, restoreFiles: restoreFiles,
                                                               force: force))
        guard case .rewound(let rewound) = reply else { throw AgentConversationFailure.unexpectedReply }
        guard let next = rewound.snapshot else { throw AgentFileConflict(paths: rewound.files.conflicts) }
        accept(next)
        let typed = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.text = typed.isEmpty ? item.text : item.text + "\n\n" + draft.text
        for file in files where AgentDraftAttachments.problem(adding: file, to: draft.attachments) == nil {
            draft.attachments.append(file)
        }
        draftGeneration += 1
        saveDraft(immediately: true)
    }

    /// Puts the files a turn changed back as they were before it. Throws `AgentFileConflict`
    /// when some changed again since, unless `force`.
    public func revert(_ checkpoint: AgentTurnCheckpoint, force: Bool = false) async throws -> AgentRevertReply {
        let client = try connectedClient()
        guard case .revert(let reply) = try await client.agentConversation(.revert(session: session, checkpoint: checkpoint.id,
                                                                                 paths: nil, force: force)) else {
            throw AgentConversationFailure.unexpectedReply
        }
        if !reply.conflicts.isEmpty, reply.reverted.isEmpty { throw AgentFileConflict(paths: reply.conflicts) }
        return reply
    }

    /// Records a turn's file changes again after recording them failed.
    public func retryCheckpoint(turn: String) async throws {
        acceptReply(try await connectedClient().agentConversation(.retryCheckpoint(session: session, turn: turn)))
    }

    /// The steps of the agent the tool call `toolUseID` started.
    public func subagentSteps(_ toolUseID: String) async throws -> AgentSubagentSteps {
        guard case .subagentSteps(let steps) = try await connectedClient().agentConversation(
            .subagentSteps(session: session, toolUseID: toolUseID)) else { throw AgentConversationFailure.unexpectedReply }
        return steps
    }

    /// Saved steps of that agent before position `before`, or the newest saved when nil.
    public func subagentEarlier(_ toolUseID: String, before: Int?) async throws -> AgentEarlierItems {
        guard case .earlier(let page) = try await connectedClient().agentConversation(
            .subagentEarlier(session: session, toolUseID: toolUseID, before: before, limit: 100)) else {
            throw AgentConversationFailure.unexpectedReply
        }
        return page
    }

    /// The whole output of a tool step the transcript keeps only part of.
    public func toolOutput(_ item: String) async throws -> AgentToolOutput {
        guard case .toolOutput(let output) = try await connectedClient().agentConversation(
            .toolOutput(session: session, item: item)) else { throw AgentConversationFailure.unexpectedReply }
        return output
    }

    /// Stops one background task or agent, leaving the rest running.
    public func stopTask(_ id: String) async throws {
        acceptReply(try await connectedClient().agentConversation(.stopTask(session: session, task: id)))
    }

    /// Archived messages that may match `query`, scanning back from `before`.
    public func searchEarlier(_ query: String, before: Int?) async throws -> AgentArchiveSearchPage {
        guard case .archiveSearch(let page) = try await connectedClient().agentConversation(
            .searchEarlier(session: session, query: query, before: before)) else { throw AgentConversationFailure.unexpectedReply }
        return page
    }

    /// The permission levels the conversation's provider honors; none once closed.
    public var permissionLevels: [AgentPermissionLevel] {
        guard let snapshot, snapshot.status != .closed else { return [] }
        return AgentPermissionLevel.levels(for: snapshot.provider)
    }

    /// What the conversation may currently do without asking.
    public var permissionLevel: AgentPermissionLevel {
        guard let snapshot else { return .default }
        return AgentPermissionLevel(provider: snapshot.provider, access: snapshot.accessMode,
                                    native: snapshot.nativePermissionMode)
    }

    /// Sets the conversation's permission level, applying access changes immediately and native
    /// modes from the next message.
    public func setPermissionLevel(_ level: AgentPermissionLevel) async throws {
        guard let snapshot, snapshot.status != .closed else { return }
        let wanted = level.settings(for: snapshot.provider)
        let client = try connectedClient()
        if wanted.native != snapshot.nativePermissionMode {
            acceptReply(try await client.agentConversation(.setNativePermissionMode(session: session, mode: wanted.native)))
        }
        if wanted.access != (snapshot.accessMode ?? .standard) {
            accept(try await client.agentChat(.setAccess(session: session, mode: wanted.access)))
        }
    }

    /// The provider's own permission modes, such as Claude Code's Accept edits.
    public var nativePermissionModes: [AgentNativePermissionMode] {
        guard let snapshot, snapshot.status != .closed else { return [] }
        return AgentNativePermissionMode.available(for: snapshot.provider)
    }

    /// Sets the provider's own permission mode from the next message; nil is its default.
    public func setNativePermissionMode(_ mode: AgentNativePermissionMode?) async throws {
        acceptReply(try await connectedClient().agentConversation(.setNativePermissionMode(session: session, mode: mode)))
    }

    /// Starts over while the agent is free: the conversation so far stays in the Mac's
    /// history and this pane begins a new one.
    public func clear() async throws {
        let client = try connectedClient()
        guard let snapshot else { throw ClientError.disconnected }
        accept(try await client.agentChat(.clear(session: session, archive: SessionId(), expectedRevision: snapshot.revision)))
    }

    /// How much of the model's context the conversation uses.
    public var contextMeter: AgentContextMeter? { AgentContextMeter(snapshot?.contextUsage) }

    /// The repositories whose conversations a mention can link to: this one, its
    /// checkout, and when it works for a project, the project's and their worktrees.
    private var relatedRepositories: Set<RepositoryId> {
        guard let server else { return [repository] }
        var related: Set<RepositoryId> = [repository]
        if let parent = server.repository(repository)?.parentId { related.insert(parent) }
        for project in server.projects.values
        where related.contains(project.project) || project.repositories.contains(where: { related.contains($0.repository) }) {
            related.insert(project.project)
            related.formUnion(project.repositories.map(\.repository))
        }
        for descriptor in server.repositories where descriptor.parentId.map(related.contains) == true {
            related.insert(descriptor.id)
        }
        return related
    }

    /// Whether the conversation works for a project rather than a single repository.
    public var inProject: Bool {
        guard let server else { return false }
        if server.repository(repository)?.isProject == true { return true }
        let parent = server.repository(repository)?.parentId
        return server.projects.values.contains { project in
            project.repositories.contains { $0.repository == repository || $0.repository == parent }
        }
    }

    /// Other conversations a mention can link to.
    public var mentionThreads: [AgentMentionThread] {
        guard let server else { return [] }
        let related = relatedRepositories
        return server.activity.agents.compactMap { agent in
            guard agent.session != session, related.contains(agent.repository) else { return nil }
            let title = agent.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return AgentMentionThread(session: agent.session, repository: agent.repository,
                                      title: title.isEmpty ? agent.provider.displayName : title)
        }
    }

    /// The provider's skills and commands for this repository, read once per kind.
    public func composerContext() async throws -> AgentComposerContextReply {
        let kind = selection.provider
        if let cached = composerContexts[kind] { return cached }
        let reply = try await connectedClient().agentComposerContext(AgentComposerContextRequest(repository: repository,
                                                                                              provider: kind))
        composerContexts[kind] = reply
        return reply
    }

    /// The repository's files, relative to its folder, read once.
    public func repositoryFiles() async throws -> [String] {
        if let files { return files }
        let request = FilesRequest(repository: repository, action: .searchFiles(limit: 20_000))
        guard case .fileList(let list) = try await connectedClient().files(request) else {
            throw AgentConversationFailure.unexpectedReply
        }
        files = list.paths
        return list.paths
    }

    // MARK: Draft

    /// The composer's text changed as the user typed.
    public func draftChanged(text: String) {
        guard draft.text != text else { return }
        draft.text = text
        saveDraft()
    }

    /// Why `attachment` can't join the draft, or nil once it has.
    public func attach(_ attachment: AgentChatAttachment) -> String? {
        if let problem = AgentDraftAttachments.problem(adding: attachment, to: draft.attachments) { return problem }
        draft.attachments.append(attachment)
        saveDraft()
        return nil
    }

    public func detach(_ id: String) {
        draft.attachments.removeAll { $0.id == id }
        saveDraft()
    }

    /// The review comments on `checkpoint`'s changes.
    public func reviewComments(for checkpoint: String) -> [AgentReviewComment] {
        draft.reviewComments.filter { $0.checkpoint == checkpoint }
    }

    /// Replaces the review comments on `checkpoint`'s changes.
    public func setReviewComments(_ comments: [AgentReviewComment], for checkpoint: String) {
        draft.reviewComments.removeAll { $0.checkpoint == checkpoint }
        draft.reviewComments += comments
        saveDraft(immediately: true)
    }

    /// Adds the comments on `checkpoint` to the end of the message, without
    /// sending it, and lets them go. Returns why it can't.
    public func addReviewToDraft(_ checkpoint: String) -> String? {
        guard draftRestored else { return "The message isn't ready yet. Try again in a moment." }
        let comments = reviewComments(for: checkpoint)
        guard !comments.isEmpty else { return nil }
        let text = AgentReviewComment.prompt(comments)
        let separator = draft.text.isEmpty ? "" : "\n\n"
        guard draft.text.utf8.count + separator.utf8.count + text.utf8.count <= 256 * 1024 else {
            return "These comments would make the message too long. Shorten the message or the comments first."
        }
        draft.text += separator + text
        draft.reviewComments.removeAll { $0.checkpoint == checkpoint }
        draftGeneration += 1
        saveDraft(immediately: true)
        return nil
    }

    /// Keeps what's been answered so far in a question's form; private answers are never saved.
    public func questionAnswersChanged(_ answers: [String: [String]], for item: AgentChatItem) {
        let secrets = Set(item.questionnaire?.questions.filter(\.secret).map(\.id) ?? [])
        let kept = answers.filter { !secrets.contains($0.key) && !$0.value.isEmpty }
        guard draft.answers[item.id] ?? [:] != kept else { return }
        draft.answers[item.id] = kept.isEmpty ? nil : kept
        saveDraft()
    }

    private func forgetAnsweredQuestions() {
        let pending = Set(items.filter { $0.questionnaire != nil && !$0.isComplete }.map(\.id))
        let kept = draft.answers.filter { pending.contains($0.key) }
        guard kept.count != draft.answers.count else { return }
        draft.answers = kept
        saveDraft()
    }

    private func restoreDraft() {
        guard let drafts else {
            draftRestored = true
            return
        }
        Task {
            let saved = await drafts.read(session)
            // Anything typed before the file was read wins over it.
            if let saved, draft.text.isEmpty, draft.attachments.isEmpty {
                draft = saved
                draftGeneration += 1
            }
            draftRestored = true
        }
    }

    private func saveDraft(immediately: Bool = false) {
        guard let drafts, draftRestored else { return }
        draftRevision += 1
        let revision = draftRevision
        let draft = draft
        let session = session
        draftSave?.cancel()
        draftSave = Task {
            if !immediately {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            do {
                try await drafts.write(draft, session: session, revision: revision)
            } catch {
                Self.log.error("Couldn't save an agent draft: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    // MARK: Commands

    /// Sends the draft, with the chat's current model, effort and plan mode.
    /// While the agent works the server queues it for the next turn. The
    /// draft clears once the server has it; edits typed meanwhile stay.
    public func send() {
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, canSend, !text.isEmpty || !draft.attachments.isEmpty else { return }
        let attachments = draft.attachments
        var prompt = AgentPrompt(text: text, model: selection.model, effort: effort, provider: selection.provider,
                                 providerID: selection.providerID, planMode: planMode, attachments: attachments)
        // A retry of the same message keeps its id, so the server takes it only once.
        if let previous = draft.submission, previous.text == text, previous.attachments == attachments {
            prompt = previous
        }
        draft.submission = prompt
        saveDraft(immediately: true)
        interrupted = nil
        submit(Submission(prompt: prompt, text: draft.text, attachments: Set(attachments.map(\.id))))
    }

    /// A message on its way, and the draft it came from.
    struct Submission {
        var prompt: AgentPrompt
        /// The draft's text when sent, cleared once the server has it unless edited meanwhile.
        var text: String
        var attachments: Set<String>
    }

    /// Submits `submission`. When the connection drops under it, it goes
    /// again, with the same id, once the server is back.
    private func submit(_ submission: Submission) {
        guard server?.client != nil else {
            // Not connected right now, such as just back in the app: it goes once the Mac answers.
            interrupted = submission
            error = Self.waitingMessage
            return
        }
        let prompt = submission.prompt
        submitting = true
        run(.submit(session: session, prompt: prompt),
            onConnectionLoss: { [weak self] in
                guard let self else { return }
                interrupted = submission
                error = Self.waitingMessage
                // A request that went unanswered on a connection that looks open:
                // find out whether it still works.
                server?.probeConnection()
            }) { [weak self] in
            guard let self else { return }
            submitting = false
            if draft.submission?.id == prompt.id { draft.submission = nil }
            draft.attachments.removeAll { submission.attachments.contains($0.id) }
            if draft.text == submission.text { draft.text = "" }
            draftGeneration += 1
            saveDraft(immediately: true)
        } finally: { [weak self] in
            self?.submitting = false
            self?.server?.workMayHaveSettled()
        }
        // A connection that died quietly, such as while the phone slept, is
        // found within seconds instead of when the message times out.
        server?.probeConnection()
    }

    /// Chooses the provider and model for the next message; nil is the provider's default model.
    public func select(provider: AgentProviderConfig, model: String?) {
        guard canSelect(provider) else { return }
        selection = AgentSelection(provider: provider.kind, providerID: provider.id, model: model)
        let supported = selectedModel?.reasoningEfforts ?? []
        if let effort, !supported.contains(effort) { self.effort = nil }
    }

    public func select(effort: AgentReasoningEffort?) {
        self.effort = effort
    }

    /// Answers an approval; `always` also lets the same tool run without asking for the
    /// rest of the conversation.
    public func approve(_ item: AgentChatItem, allow: Bool, always: Bool = false) {
        run(.approve(session: session, request: item.id, allow: allow, always: always ? true : nil))
    }

    /// The approval the agent is waiting on, answered in its panel above the composer.
    public var pendingApproval: AgentChatItem? {
        items.first(where: \.isPendingApproval)
    }

    /// The provider's own commands the conversation offers, by name.
    public var providerCommands: Set<String> {
        Set((snapshot?.commands ?? []) + (snapshot?.commandDescriptors ?? []).map(\.name))
    }

    /// Compacting runs the provider's `/compact` as a prompt of its own.
    public var canCompact: Bool { canSend && !busy && providerCommands.contains("compact") }

    /// Summarizes the conversation so far to free context, leaving the draft alone.
    public func compact() {
        guard canCompact else { return }
        let prompt = AgentPrompt(text: "/compact", model: selection.model, effort: effort, provider: selection.provider,
                                 providerID: selection.providerID, planMode: planMode, attachments: [])
        run(.submit(session: session, prompt: prompt))
    }

    /// Answers the pending question, or dismisses it when `cancelled`.
    public func answer(_ item: AgentChatItem, answers: [String: [String]], cancelled: Bool) {
        run(.answer(session: session, request: item.id, answers: cancelled ? [:] : answers, cancelled: cancelled))
    }

    /// Plan mode applies from the next turn, so it changes only while the agent is free.
    public func togglePlanMode() {
        guard !busy, snapshot != nil else { return }
        guard status == .idle || status == .failed else {
            error = "Stop the current response before changing plan mode."
            return
        }
        run(.setPlan(session: session, enabled: !planMode))
    }

    public func interrupt() {
        guard isRunning || hasActiveQueue else { return }
        run(.interrupt(session: session), exclusive: false)
    }

    // MARK: Queue

    /// Changes a queued prompt's text; `useCurrentSettings` also gives it the
    /// model, effort and plan mode now chosen. Its files stay with it.
    public func editQueued(_ prompt: AgentQueuedPrompt, text: String, useCurrentSettings: Bool) {
        let settings = useCurrentSettings
            ? AgentQueuedSettings(model: effectiveModel, effort: effort, planMode: planMode) : nil
        run(.editQueued(session: session, id: prompt.id, text: text, expectedRevision: prompt.revision, settings: settings))
    }

    public func removeQueued(_ prompt: AgentQueuedPrompt) {
        run(.removeQueued(session: session, id: prompt.id, expectedRevision: prompt.revision))
    }

    /// Sends a queued prompt now, ahead of the rest.
    public func deliverQueued(_ prompt: AgentQueuedPrompt) {
        run(.deliverQueued(session: session, id: prompt.id, expectedRevision: prompt.revision))
    }

    /// The queued prompt before `prompt` that it can move ahead of.
    public func earlierQueued(than prompt: AgentQueuedPrompt) -> AgentQueuedPrompt? {
        guard prompt.state == .queued, let index = queuedPrompts.firstIndex(where: { $0.id == prompt.id }) else { return nil }
        return queuedPrompts[..<index].last { $0.state == .queued }
    }

    public func moveQueuedEarlier(_ prompt: AgentQueuedPrompt) {
        guard let earlier = earlierQueued(than: prompt) else { return }
        run(.moveQueued(session: session, id: prompt.id, beforeID: earlier.id, expectedRevision: prompt.revision))
    }

    public func resumeQueue() {
        run(.resumeQueue(session: session))
    }

    // MARK: Rate-limit resume

    /// The user prompt of the last turn when it failed or was interrupted and can be retried.
    public var retryableTurnItem: AgentChatItem? {
        guard let snapshot, snapshot.status == .idle || snapshot.status == .failed, !hasActiveQueue,
              let turn = snapshot.turns?.last, turn.completedAt != nil,
              turn.outcome == .failed || turn.outcome == .interrupted,
              let item = snapshot.items.last(where: { $0.id == turn.userItemID }),
              item.kind == .user, !item.isAutomaticTurn else { return nil }
        return item
    }

    /// The usage limit the last turn stopped at, while it can be retried.
    public var rateLimitStop: AgentRateLimitStop? {
        guard retryableTurnItem != nil, let turn = snapshot?.turns?.last, turn.outcome == .failed else { return nil }
        return turn.rateLimit
    }

    /// The queued prompt currently scheduled for a future reset time, if any.
    public var scheduledRetry: AgentQueuedPrompt? {
        queuedPrompts.first { $0.state == .queued && $0.scheduledAt != nil }
    }

    /// Whether the user asked this conversation to continue by itself after usage limits.
    public var autoResume: Bool { snapshot?.autoResume == true }

    /// Auto-Resume has the server continue this conversation each time a usage limit stops
    /// it, starting with this stop; while on, or with a resume scheduled, it cancels instead.
    public func toggleResumeAtReset() {
        if autoResume {
            run(.setAutoResume(session: session, enabled: false))
            return
        }
        if let scheduled = scheduledRetry {
            run(.removeQueued(session: session, id: scheduled.id, expectedRevision: scheduled.revision))
            return
        }
        guard !busy, canSend, retryableTurnItem != nil,
              let resets = rateLimitStop?.resetsAt, resets > Date() else { return }
        run(.setAutoResume(session: session, enabled: true))
    }

    /// Runs one command. `exclusive` commands wait for none other to be on its way.
    private func run(_ request: AgentChatRequest, exclusive: Bool = true,
                     onConnectionLoss: (() -> Void)? = nil,
                     onSuccess: (() -> Void)? = nil, finally: (() -> Void)? = nil) {
        guard !exclusive || !busy else {
            finally?()
            return
        }
        guard let client = server?.client else {
            error = "Not connected to the Mac right now. Try again in a moment."
            finally?()
            return
        }
        if exclusive { busy = true }
        Task {
            defer {
                if exclusive { busy = false }
                finally?()
            }
            do {
                let reply = try await client.agentChat(request)
                onSuccess?()
                accept(reply)
            } catch let failure as ClientError where failure.isConnectionLoss && onConnectionLoss != nil {
                onConnectionLoss?()
            } catch let failure as ClientError {
                error = failure.description
            } catch {}
        }
    }
}

/// The provider and model a message goes to.
public struct AgentSelection: Equatable, Sendable {
    public var provider: AgentChatProvider
    /// The Mac's provider of `provider`'s kind, such as a second account; nil is the kind's built-in one.
    public var providerID: String?
    /// Nil is the provider's default model.
    public var model: String?

    public init(provider: AgentChatProvider, providerID: String? = nil, model: String? = nil) {
        self.provider = provider
        self.providerID = providerID == provider.rawValue ? nil : providerID
        self.model = model
    }

    /// The provider's ID, a built-in one's being its kind's name.
    public var providerKey: String { providerID ?? provider.rawValue }
}

extension ClientError {
    /// The connection dropped or stopped answering, so the request may go
    /// again once it's back; the server takes a resubmitted prompt only once.
    var isConnectionLoss: Bool {
        switch self {
        case .disconnected, .timeout, .transport: true
        default: false
        }
    }
}
