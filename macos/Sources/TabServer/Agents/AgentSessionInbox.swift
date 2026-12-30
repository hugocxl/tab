import Foundation
import TabCore
import TabProtocol

/// A queued prompt's delivery was stopped before the agent received it.
struct AgentDeliveryNotStarted: LocalizedError {
    var errorDescription: String? { "Delivery was cancelled before it began." }
}

/// Prompt queue, scheduled retries, and idle runtime reaping for `AgentSessions`.
extension AgentSessions {
    /// Delivers the queue's scheduled prompt when its wall-clock time comes, so Mac sleep
    /// doesn't push a rate-limit reset retry hours into the future. Call on `queue`.
    func wakeInbox(_ entry: Entry, at date: Date) {
        cancelInboxWake(entry)
        let delay = max(0, date.timeIntervalSince(now()))
        let session = entry.snapshot.session
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(wallDeadline: .now() + delay + 0.01)
        timer.setEventHandler { [weak self] in
            entry.inboxWakeTimer?.cancel()
            entry.inboxWakeTimer = nil
            guard let self, self.entries[session] === entry, !self.stopping else { return }
            self.drainInbox(entry)
        }
        entry.inboxWakeTimer = timer
        timer.resume()
    }

    func cancelInboxWake(_ entry: Entry) {
        entry.inboxWakeTimer?.cancel()
        entry.inboxWakeTimer = nil
    }

    /// Retires an idle provider process after `idleRuntimeTimeout` when its conversation can
    /// transparently resume on the next prompt, freeing RAM and file descriptors. Call on `queue`.
    func scheduleIdleRetire(_ entry: Entry) {
        cancelIdleRetire(entry)
        guard idleRuntimeTimeout > 0, !stopping,
              let runtime = entry.runtime, runtime.canResumeSession,
              entry.snapshot.status == .idle,
              entry.snapshot.providerSession != nil,
              !entry.submitting, !entry.steering, entry.deliveryID == nil,
              entry.interrupting == nil, entry.approving.isEmpty,
              entry.snapshot.subagents?.contains(where: { $0.status == .running }) != true else { return }
        let session = entry.snapshot.session
        let generation = entry.generation
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + idleRuntimeTimeout)
        timer.setEventHandler { [weak self] in
            entry.idleRetireTimer?.cancel()
            entry.idleRetireTimer = nil
            guard let self, !self.stopping, self.entries[session] === entry,
                  entry.generation == generation,
                  let runtime = entry.runtime, runtime.canResumeSession,
                  entry.snapshot.status == .idle,
                  entry.snapshot.providerSession != nil,
                  !entry.submitting, !entry.steering, entry.deliveryID == nil,
                  entry.interrupting == nil, entry.approving.isEmpty,
                  entry.snapshot.subagents?.contains(where: { $0.status == .running }) != true else { return }
            // Retiring the provider ends its whole process group, and with it a dev server
            // the person asked for; it is checked again after another spell, so it retires
            // once that work ends. The cost is an idle agent's memory.
            if runtime.runsOtherProcesses { return self.scheduleIdleRetire(entry) }
            self.retireRuntime(entry)
        }
        entry.idleRetireTimer = timer
        timer.resume()
    }

    func cancelIdleRetire(_ entry: Entry) {
        entry.idleRetireTimer?.cancel()
        entry.idleRetireTimer = nil
    }

    /// Holds `entry`'s queue for a stop: saved when it can be, else only in memory, as a
    /// stop must never depend on the queue's storage.
    func pauseQueueForStop(_ entry: Entry) {
        do { try mutateInbox(entry) { $0.paused = true } } catch {
            entry.inbox.paused = true
            entry.snapshot.queuePaused = true
            touch(entry)
        }
    }

    func mutateInbox(_ entry: Entry, _ change: (inout AgentPromptInbox) throws -> Void) throws {
        if let blocked = entry.inboxBlocked { throw AgentRuntimeError("Queue storage is unavailable: " + blocked) }
        var next = entry.inbox
        try change(&next)
        entry.inbox = next
        entry.snapshot.queuedPrompts = next.visible
        entry.snapshot.queuePaused = next.paused
        if next.paused || !next.records.contains(where: { $0.display?.state == .queued && $0.notBefore != nil }) {
            cancelInboxWake(entry)
        }
        let file = inboxFile(entry.snapshot.session)
        let savedInbox = next
        entry.inboxSaves &+= 1
        let sequence = entry.inboxSaves
        writer.async { [self] in
            do {
                try savedInbox.save(file)
                queue.async {
                    entry.inboxSaved = max(entry.inboxSaved, sequence)
                    entry.inboxError = nil
                }
            } catch {
                let message = "Queue could not be saved: " + error.localizedDescription
                ServerLog.error("agent queue save failed: \(entry.snapshot.session): \(error)")
                queue.async { [self] in
                    // A later save holds the whole queue, and reports its own outcome.
                    guard entry.inboxSaves == sequence else { return }
                    let reported = entry.inboxError != nil
                    entry.inboxError = message
                    entry.inbox.paused = true
                    entry.snapshot.queuePaused = true
                    if !reported { entry.snapshot.items.append(AgentChatItem(kind: .notice, text: message)) }
                    touch(entry)
                }
            }
        }
        touch(entry)
        persist(entry)
    }

    /// `byParent`: the agent that started this conversation asked, so the work is reported to it.
    func handleInbox(_ request: AgentChatRequest, entry: Entry, byParent: Bool) throws -> Bool {
        switch request {
        case .submit(_, let prompt):
            // A new message after a stop or failure is the user carrying on, so it
            // resumes the queue. Prompts that need review stay put, and a reconnect
            // resending a prompt already accepted changes nothing.
            try mutateInbox(entry) { inbox in
                let resent = inbox.records.contains { $0.id == prompt.id }
                try inbox.submit(prompt)
                if !resent, byParent { inbox.records[inbox.records.count - 1].byParent = true }
                guard !resent, inbox.paused else { return }
                inbox.paused = false
                // It answers what the user just saw, so it goes ahead of prompts held by the stop.
                if let first = inbox.records.firstIndex(where: { $0.display?.state == .queued }),
                   first < inbox.records.count - 1 {
                    inbox.records.insert(inbox.records.removeLast(), at: first)
                    for i in inbox.records.indices where inbox.records[i].display != nil { inbox.records[i].display?.revision += 1 }
                }
            }
            drainInbox(entry)
        case .schedule(_, let prompt, let at):
            try mutateInbox(entry) { inbox in
                // A reconnect resending the schedule changes nothing, even once delivered.
                guard !inbox.records.contains(where: { $0.id == prompt.id }) else { try inbox.submit(prompt); return }
                try inbox.submit(prompt)
                let index = inbox.records.count - 1
                if byParent { inbox.records[index].byParent = true }
                inbox.records[index].notBefore = at
                inbox.records[index].display?.scheduledAt = at
                // Choosing when to resume is the user carrying on, as a new message is.
                inbox.paused = false
                if let first = inbox.records.firstIndex(where: { $0.display?.state == .queued }), first < index {
                    inbox.records.insert(inbox.records.removeLast(), at: first)
                    for i in inbox.records.indices where inbox.records[i].display != nil { inbox.records[i].display?.revision += 1 }
                }
            }
            drainInbox(entry)
        case .editQueued(_, let id, let text, let revision, let settings):
            try mutateInbox(entry) { inbox in
                let index = try inbox.index(id, revision: revision)
                if let settings {
                    inbox.records[index].prompt?.model = settings.model
                    inbox.records[index].prompt?.effort = settings.effort
                    inbox.records[index].prompt?.planMode = settings.planMode
                }
                inbox.records[index].prompt?.text = text
                if let prompt = inbox.records[index].prompt { try prompt.validate() }
                inbox.records[index].display?.text = text
                inbox.records[index].display?.revision += 1
            }
        case .moveQueued(_, let id, let before, let revision):
            try mutateInbox(entry) { inbox in
                let index = try inbox.index(id, revision: revision)
                guard inbox.records[index].display?.state == .queued,
                      let target = inbox.records.firstIndex(where: { $0.id == before && $0.display?.state == .queued }), index != target else {
                    throw AgentRuntimeError("Only undelivered prompts can be reordered.")
                }
                let record = inbox.records.remove(at: index)
                inbox.records.insert(record, at: target > index ? target - 1 : target)
                for i in inbox.records.indices where inbox.records[i].display != nil { inbox.records[i].display?.revision += 1 }
            }
        case .removeQueued(_, let id, let revision):
            try mutateInbox(entry) { inbox in
                let index = try inbox.index(id, revision: revision)
                inbox.records[index].prompt = nil
                inbox.records[index].display = nil
            }
        case .editQueuedPrompt(_, let id, let revision, let edit):
            try mutateInbox(entry) { try $0.edit(id, revision: revision, edit) }
        case .resumeQueue:
            try mutateInbox(entry) { $0.paused = false }
            drainInbox(entry)
        case .setAutoResume(_, let enabled):
            try setAutoResume(entry, enabled: enabled)
        case .deliverQueued(_, let id, let revision):
            let index = try entry.inbox.index(id, revision: revision)
            try deliverInbox(entry, index: index)
        default: return false
        }
        return true
    }

    /// An attachment still in memory: a queued prompt's, or a sent message's not yet on disk.
    func queuedAttachment(_ request: AgentAttachmentRequest) -> AgentAttachmentReply? {
        queue.sync { () -> AgentChatAttachment? in
            guard let entry = entries[request.session] else { return nil }
            if let staging = entry.stagingAttachments[request.item]?.first(where: { $0.id == request.attachment }) { return staging }
            return entry.inbox.records.first { $0.id == request.item && $0.display != nil }?
                .prompt?.attachments.first { $0.id == request.attachment }
        }.map(AgentAttachmentReply.init(attachment:))
    }

    func drainInbox(_ entry: Entry) {
        // A failed turn pauses the queue, so only the user resuming it delivers after one.
        guard !stopping, entry.snapshot.status == .idle || entry.snapshot.status == .failed,
              !entry.submitting, entry.deliveryID == nil, !restoreHoldsWork(entry),
              entry.interrupting == nil, !entry.inbox.paused,
              let index = entry.inbox.records.firstIndex(where: { $0.display?.state == .queued }) else { return }
        // A prompt scheduled for later holds the queue behind it until its time.
        if let due = entry.inbox.records[index].notBefore, due > now() {
            wakeInbox(entry, at: due)
            return
        }
        do { try deliverInbox(entry, index: index) }
        catch {
            try? mutateInbox(entry) { $0.paused = true }
            entry.snapshot.items.append(AgentChatItem(kind: .notice, text: "Queue paused: " + error.localizedDescription))
            touch(entry)
        }
    }

    /// The agents the reports in the records at `indices` are about, each of a group's.
    private func reportsOn(_ entry: Entry, _ indices: Set<Int>) -> Set<SessionId> {
        var found: Set<SessionId> = []
        for index in indices {
            let record = entry.inbox.records[index]
            if let child = record.report { found.insert(child) }
            if let group = record.reportGroup {
                found.formUnion(entries.values.filter {
                    $0.snapshot.parent == entry.snapshot.session && $0.threadGroup == group
                }.map(\.snapshot.session))
            }
        }
        return found
    }

    private func deliverInbox(_ entry: Entry, index: Int) throws {
        guard !entry.submitting, entry.deliveryID == nil, entry.interrupting == nil,
              entry.snapshot.status != .waiting, entry.snapshot.status != .closed,
              var prompt = entry.inbox.records[index].prompt else {
            throw AgentRuntimeError("Wait for the current interaction before delivering this prompt.")
        }
        let report = entry.inbox.records[index].report != nil || entry.inbox.records[index].reportGroup != nil
        var coalescedIndices: [Int] = []
        if report {
            // Coalesce any other ready queued reports into one digest turn so a parent with
            // multiple finishing children wakes once instead of once per child.
            var texts = [prompt.text]
            for other in entry.inbox.records.indices where other != index {
                let record = entry.inbox.records[other]
                guard record.report != nil || record.reportGroup != nil, record.display?.state == .queued, record.notBefore == nil,
                      let extra = record.prompt?.text else { continue }
                let candidate = texts.joined(separator: "\n\n---\n\n") + "\n\n---\n\n" + extra
                guard candidate.utf8.count <= Limits.maxInput else { break }
                texts.append(extra)
                coalescedIndices.append(other)
            }
            if !coalescedIndices.isEmpty {
                prompt.text = "Updates from \(texts.count) agents:\n\n" + texts.joined(separator: "\n\n---\n\n")
            }
            // A report goes to the conversation as it is now, not as it was when queued.
            prompt.model = entry.snapshot.model
            prompt.effort = entry.snapshot.reasoningEffort
            prompt.provider = entry.snapshot.provider
            prompt.providerID = entry.snapshot.providerID
            prompt.planMode = entry.snapshot.planMode == true
        }
        if restoreHoldsWork(entry) { throw AgentRuntimeError("Files are being restored in this folder. The prompt waits until the restore finishes.") }
        if entry.snapshot.status == .working {
            guard prompt.model == entry.snapshot.model, prompt.effort == entry.snapshot.reasoningEffort,
                  Self.keepsProvider(prompt, entry.snapshot), prompt.planMode == (entry.snapshot.planMode == true) else {
                throw AgentRuntimeError("This prompt uses different model or plan settings. It must wait for the next turn.")
            }
        } else { entry.snapshot.planMode = prompt.planMode }
        let children = report ? reportsOn(entry, Set([index] + coalescedIndices)) : []
        try mutateInbox(entry) { inbox in
            if !coalescedIndices.isEmpty {
                inbox.records[index].prompt = prompt
                inbox.records[index].display?.text = prompt.text
                for other in coalescedIndices {
                    inbox.records[other].prompt = nil
                    inbox.records[other].display = nil
                }
            }
            inbox.records[index].display?.state = .delivering
            inbox.records[index].notBefore = nil
            inbox.records[index].display?.scheduledAt = nil
            inbox.records[index].display?.error = nil
            inbox.records[index].display?.revision += 1
        }
        // Where its other threads stand comes with the report, so the agent needn't ask. What Tab itself
        // sent it back for says nothing of others.
        var taken: [SessionId: String] = [:]
        var sentText = prompt.text
        if report, children != [entry.snapshot.session] {
            for child in children { taken[child] = entries[child]?.reportedOutcome }
            if let board = board(for: entry, leavingOut: children) {
                let whole = sentText + "\n\n" + AgentReportFraming.agentOnly(board)
                if whole.utf8.count <= Limits.maxInput { sentText = whole }
                entry.restatesBoard = false
            }
        }
        let marked = entry.inboxSaves
        let attemptID = UUID().uuidString
        entry.deliveryID = attemptID
        entry.deliveryCancelled = false
        entry.deliveringReport = report
        entry.deliveringByParent = entry.inbox.records[index].byParent == true
        let id = entry.snapshot.session
        let delivered = Reply { [self] outcome in
            queue.async { [self] in
                entry.deliveryID = nil
                entry.deliveringReport = false
                entry.deliveringByParent = false
                do {
                    try mutateInbox(entry) { inbox in
                        guard let index = inbox.records.firstIndex(where: { $0.id == prompt.id }) else { return }
                        switch outcome {
                        case .success(let snapshot) where snapshot.status != .failed && snapshot.status != .closed:
                            entry.reportsTaken.merge(taken) { _, new in new }
                            inbox.records[index].prompt = nil
                            inbox.records[index].display = nil
                        case .success(let snapshot) where snapshot.status == .failed && snapshot.turns?.last?.rateLimit != nil:
                            // The agent got it and its turn stopped at a usage limit, which the
                            // turn records and a resume at the reset answers; the queue stays as
                            // that stop left it.
                            inbox.records[index].prompt = nil
                            inbox.records[index].display = nil
                        case .failure(let error) where error is AgentDeliveryNotStarted:
                            // The agent never saw it, so it waits in the held queue as it was.
                            inbox.paused = true
                            inbox.records[index].display?.state = .queued
                            inbox.records[index].display?.revision += 1
                        default:
                            inbox.paused = true
                            inbox.records[index].display?.state = .uncertain
                            inbox.records[index].display?.error = "Delivery did not finish cleanly. Review the conversation before sending again."
                            inbox.records[index].display?.revision += 1
                        }
                    }
                } catch { entry.inboxError = error.localizedDescription }
                drainInbox(entry)
                if entry.snapshot.status == .idle { scheduleIdleRetire(entry) }
            }
        }
        // The prompt is durably marked delivering before the provider sees it. Enqueued
        // now, the delivery starts ahead of the reply to the submit that queued it, so
        // that reply already shows the message in the conversation.
        writer.async { [self] in
            queue.async { [self] in
                do {
                    guard entry.inboxSaved >= marked else { throw AgentRuntimeError(entry.inboxError ?? "Queue could not be saved.") }
                    guard !stopping, entry.snapshot.status != .closed, entry.deliveryID == attemptID, !entry.deliveryCancelled else {
                        throw AgentDeliveryNotStarted()
                    }
                    try begin(.send(session: id, text: sentText, model: prompt.model, reasoningEffort: prompt.effort,
                                    provider: prompt.provider, attachments: prompt.attachments, providerID: prompt.providerID),
                              continuation: delivered, deliveryID: attemptID)
                } catch { delivered.resume(throwing: error) }
            }
        }
    }
}
