import AppKit
import TabClient
import TabCore
import TabProtocol
import XCTest
@testable import TabApp

/// Running and finished agents in the pane, their steps, and the notices around them.
@MainActor
final class AgentSubagentPaneTests: XCTestCase {
    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition not met", file: file, line: line)
    }

    func testFinishedAgentsStayWithTheirOutcomeUntilDismissedAndOldServersStillShowRunningOnes() throws {
        let view = AgentSubagentsView(frame: NSRect(x: 0, y: 0, width: 700, height: 120))
        let start = Date().addingTimeInterval(-65)
        let running = AgentSubagent(id: "a", toolUseID: "t-a", description: "Audit fixtures", agentType: "Explore",
                                    activity: "Reading tests", startedAt: start)
        var failed = AgentSubagent(id: "b", toolUseID: "t-b", description: "Run checks", status: .failed,
                                   activity: "Build broke", startedAt: start, finishedAt: start.addingTimeInterval(12))
        view.update([running, failed])
        XCTAssertEqual(view.shown.map(\.id), ["a", "b"])
        view.layoutSubtreeIfNeeded()
        let labels = all(view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains("Explore · Reading tests"), "\(labels)")
        XCTAssertTrue(labels.contains { $0.hasSuffix("1m 05s") || $0.hasSuffix("1m 06s") }, "A running agent shows its elapsed time: \(labels)")
        XCTAssertTrue(labels.contains("Failed · Build broke"))
        XCTAssertTrue(labels.contains("12s"), "A finished agent shows how long it ran")
        let failedLabel = try XCTUnwrap(all(view).compactMap { $0 as? NSTextField }.first { $0.stringValue == "Failed · Build broke" })
        XCTAssertEqual(failedLabel.textColor, AppTheme.shared.danger, "Failure is obvious")
        view.dismiss("b")
        XCTAssertEqual(view.shown.map(\.id), ["a"])
        failed.activity = "Still broke"
        view.update([running, failed])
        XCTAssertEqual(view.shown.map(\.id), ["a"], "A dismissed agent stays dismissed")
        view.update([running])
        XCTAssertEqual(view.shown.map(\.id), ["a"], "A dismissed agent stays dismissed once it leaves the list")
    }

    func testRowOpensItsStepsInPlaceAndItsMenuStillRevealsTheToolRow() async throws {
        let store = AgentSubagentStepsStore()
        var reads = 0
        store.fetch = { id in
            reads += 1
            return AgentSubagentSteps(toolUseID: id, items: [
                AgentChatItem(id: "p", kind: .user, text: "Look around"),
                AgentChatItem(id: "s1", kind: .tool, text: "WebSearch", tool: .init(name: "WebSearch", category: .web, input: #"{"query":"swift testing"}"#,
                                                                                   status: .completed)),
                AgentChatItem(id: "s2", kind: .tool, text: "Bash", tool: .init(name: "Bash", category: .command, input: #"{"command":"make"}"#,
                                                                              status: .failed)),
                AgentChatItem(id: "s3", kind: .assistant, text: "Found it.\nMore"),
            ])
        }
        let view = AgentSubagentsView(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
        view.steps = store
        var resized: [Bool] = []
        view.onResize = { resized.append($0) }
        var revealed: String?
        view.onReveal = { revealed = $0 }
        view.update([AgentSubagent(id: "a", toolUseID: "tool", description: "Audit", status: .completed)])
        let closed = view.preferredHeight
        XCTAssertEqual(closed, AgentSubagentsView.headerHeight + 4 + AgentSubagentRow.headerHeight)
        let row = try XCTUnwrap(all(view).compactMap { $0 as? AgentSubagentRow }.first)
        XCTAssertTrue(row.accessibilityPerformPress(), "Pressing a row opens its steps")
        XCTAssertTrue(row.expanded)
        XCTAssertEqual(resized, [true], "Opening is the reader's own move")
        try await wait { row.stepLines.count == 3 }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(row.stepLines.first, .init(title: "Search web", detail: "swift testing"), "\(row.stepLines)")
        XCTAssertEqual(row.stepLines[1].status, "Failed")
        XCTAssertTrue(row.stepLines[1].failed)
        XCTAssertEqual(row.stepLines[2], .init(title: "", detail: "Found it."), "Prose shows its first line; the prompt is left out")
        XCTAssertGreaterThan(view.preferredHeight, closed + 3 * AgentSubagentStepsList.lineHeight - 1)
        XCTAssertNil(view.window, "Steps open in place, not in a window")

        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(row.menu(for: event))
        XCTAssertNotNil(menu.items.first { $0.title == "Hide Steps" })
        let item = try XCTUnwrap(menu.items.first { $0.title == "Show in Conversation" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertEqual(revealed, "tool")

        XCTAssertTrue(row.accessibilityPerformPress())
        XCTAssertFalse(row.expanded)
        XCTAssertEqual(view.preferredHeight, closed)
        XCTAssertTrue(row.accessibilityPerformPress())
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(reads, 1, "Steps already read show again without another read")

        view.toggleCollapsed()
        XCTAssertEqual(view.preferredHeight, AgentSubagentsView.headerHeight, "The summary line folds the box")
        XCTAssertEqual(AgentSubagentsView.summary([AgentSubagent(id: "a", description: "A", status: .completed),
                                                   AgentSubagent(id: "b", description: "B", status: .completed)]), "Ran 2 agents")
        XCTAssertEqual(AgentSubagentsView.summary([AgentSubagent(id: "a", description: "A", agentType: "Shell")]), "Running 1 task")
    }

    func testOpenStepsFollowTheAgentThroughSnapshots() async throws {
        _ = NSApplication.shared
        let session = SessionId(), repository = RepositoryId()
        var agent = AgentSubagent(id: "a", toolUseID: "tool", description: "Audit", background: true, steps: 1)
        var snapshot = AgentChatSnapshot(session: session, repository: repository, provider: .claude, providerSession: "p",
                                         status: .idle, revision: 2)
        snapshot.subagents = [agent]
        var steps = [AgentChatItem(id: "s1", kind: .tool, text: "Bash", tool: .init(name: "Bash", category: .command,
                                                                                   input: #"{"command":"ls"}"#, status: .completed))]
        var reads = 0
        let pane = AgentPaneController(session: session, repository: repository, provider: .claude) { _ in snapshot }
        defer { pane.dispose() }
        pane.conversationRequest = { request in
            if case .readSince = request { return .notADelta }
            guard case .subagentSteps(_, let id) = request else { throw ModelError("unexpected") }
            reads += 1
            return .subagentSteps(AgentSubagentSteps(toolUseID: id, items: steps))
        }
        pane.refresh()
        try await wait { pane.snapshot != nil && !pane.surface.subagents.shown.isEmpty }
        pane.surface.subagents.toggle("a")
        let row = try XCTUnwrap(all(pane.surface.subagents).compactMap { $0 as? AgentSubagentRow }.first)
        try await wait { row.stepLines.count == 1 }
        XCTAssertEqual(reads, 1)
        steps.append(AgentChatItem(id: "s2", kind: .assistant, text: "Found it"))
        agent.steps = 2
        snapshot.subagents = [agent]
        snapshot.revision += 1
        pane.sessionChanged(session: session, revision: snapshot.revision)
        try await wait { row.stepLines.count == 2 }
        XCTAssertEqual(reads, 2, "A step count change reads them again; nothing polls")
        pane.surface.subagents.toggle("a")
        agent.steps = 3
        snapshot.subagents = [agent]
        snapshot.revision += 1
        pane.sessionChanged(session: session, revision: snapshot.revision)
        try await wait { pane.snapshot?.subagents?.first?.steps == 3 }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(reads, 2, "Closed steps aren't read until opened again")
        pane.surface.subagents.toggle("a")
        try await wait { reads == 3 }
    }

    /// T1: a step that changes in place, and a kept window that rolls over, change the
    /// agent's content revision but not its count; open steps follow the revision and
    /// coalesce what arrives while a read is in flight.
    func testStepsFollowContentRevisionsAndCoalesceReadsInFlight() async throws {
        var tool = AgentChatItem(id: "t1", kind: .tool, text: "Bash", isComplete: false,
                                 tool: .init(name: "Bash", category: .command, input: #"{"command":"swift test"}"#, status: .running))
        var steps = AgentSubagentSteps(toolUseID: "tool", items: [tool], revision: 1)
        var gate: CheckedContinuation<Void, Never>?
        var gated = false
        var agent = AgentSubagent(id: "a", toolUseID: "tool", description: "Audit", steps: 1, stepsRevision: 1)
        let store = AgentSubagentStepsStore()
        store.fetch = { _ in
            if gated { await withCheckedContinuation { gate = $0 } }
            return steps
        }
        func loaded() -> AgentSubagentSteps? {
            if case .loaded(let steps)? = store.state("tool") { return steps }
            return nil
        }
        defer { store.cancel() }
        store.update([agent])
        store.show("tool")
        try await wait { loaded()?.revision == 1 }
        XCTAssertEqual(store.fetchCounts["tool"], 1)

        tool.isComplete = true
        tool.tool?.status = .completed
        tool.tool?.output = "Executed 12 tests"
        steps = AgentSubagentSteps(toolUseID: "tool", items: [tool], revision: 2)
        agent.stepsRevision = 2
        store.update([agent])
        try await wait { loaded()?.items.first?.tool?.output == "Executed 12 tests" }
        XCTAssertEqual(store.fetchCounts["tool"], 2)
        store.update([agent])
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(store.fetchCounts["tool"], 2, "An unchanged revision reads nothing")

        // Three updates while a read is in flight become one more read.
        gated = true
        agent.stepsRevision = 5
        store.update([agent])
        try await wait { gate != nil }
        let reads = store.fetchCounts["tool"] ?? 0
        for revision in 6...8 {
            agent.stepsRevision = UInt64(revision)
            store.update([agent])
        }
        gated = false
        steps.revision = 8
        gate?.resume()
        try await wait { loaded()?.revision == 8 }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(store.fetchCounts["tool"], reads + 1)

        // Finishing reads once more even with the same revision.
        agent.status = .completed
        store.update([agent])
        try await wait { store.fetchCounts["tool"] == reads + 2 }
    }

    /// T5: steps past those shown, or never saved, say so.
    func testStepsListNamesWhatItDoesNotShow() {
        let list = AgentSubagentStepsList(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        let many = (0..<(AgentSubagentStepsList.maxLines + 2)).map { AgentChatItem(id: "s\($0)", kind: .assistant, text: "Step \($0)") }
        list.update(.loaded(AgentSubagentSteps(toolUseID: "tool", items: many, earlierSteps: 3, omittedSteps: 2)), isShell: false, theme: .shared)
        XCTAssertEqual(list.lines.count, AgentSubagentStepsList.maxLines)
        XCTAssertEqual(list.lines.last?.detail, "Step \(AgentSubagentStepsList.maxLines + 1)", "The newest steps show")
        XCTAssertEqual(list.note, "7 earlier steps aren't shown")
        list.update(.loaded(AgentSubagentSteps(toolUseID: "old", items: [], unavailable: true)), isShell: false, theme: .shared)
        XCTAssertEqual(list.message, "This agent's steps weren't saved.")
        list.update(.failed("Offline"), isShell: false, theme: .shared)
        XCTAssertEqual(list.message, "Offline")
        let shell = AgentChatItem(id: "sh", kind: .tool, text: "Bash", tool: .init(name: "Bash", category: .command,
                                                                                  output: (1...30).map { "line \($0)" }.joined(separator: "\n")))
        list.update(.loaded(AgentSubagentSteps(toolUseID: "sh", items: [shell])), isShell: true, theme: .shared)
        XCTAssertEqual(list.output?.split(separator: "\n").count, AgentSubagentStepsList.outputLines)
        XCTAssertTrue(list.output?.hasSuffix("line 30") == true)
    }

    func testAgentToolCallListsItsStepsAboveItsReport() async throws {
        let store = AgentSubagentStepsStore()
        store.fetch = { id in
            AgentSubagentSteps(toolUseID: id, items: [AgentChatItem(id: "r", kind: .tool, text: "Read",
                                                                    tool: .init(name: "Read", category: .read, status: .completed))])
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [], backing: .buffered, defer: true)
        let view = AgentToolDisclosure(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView?.addSubview(view)
        let item = AgentChatItem(id: "agent", kind: .tool, text: "Agent", tool: .init(
            name: "Agent", category: .subagent, input: #"{"description":"Audit","prompt":"Look"}"#,
            output: "## Findings\n\n- **One** issue", status: .completed, presentation: .dynamicTool))
        view.subagentSteps = store
        let closed = view.height(for: 600)
        view.update(item, expanded: true, theme: .shared)
        try await wait { store.fetchCounts["agent"] == 1 && { if case .loaded? = store.state("agent") { true } else { false } }() }
        view.frame.size.height = view.height(for: 600)
        view.layoutSubtreeIfNeeded()
        let list = try XCTUnwrap(all(view).compactMap { $0 as? AgentSubagentStepsList }.first)
        XCTAssertFalse(list.isHidden)
        XCTAssertEqual(list.lines.map(\.title), ["Read"])
        let text = all(view).compactMap { $0 as? NSTextView }.map(\.string)
        XCTAssertTrue(text.contains { $0.contains("Findings") && !$0.contains("##") && !$0.contains("**") }, "\(text)")
        XCTAssertFalse(all(view).contains { ($0 as? NSButton)?.title == "Show steps" }, "No window to open")
        XCTAssertGreaterThan(view.height(for: 600), closed)
        view.update(item, expanded: false, theme: .shared)
        XCTAssertFalse(store.isShown("agent"), "A closed tool call stops asking for its steps")
    }

    func testNoticeIsTheConversationsLastRowNotACardOverTheComposer() {
        let surface = AgentPaneView(frame: NSRect(x: 0, y: 0, width: 700, height: 600))
        surface.noticeMessage = "Couldn't reach the server."
        surface.retry.isHidden = false
        surface.layoutSubtreeIfNeeded()
        XCTAssertFalse(surface.feedback.isDescendant(of: surface.panelDocument), "An empty conversation keeps it above the composer")
        surface.render(AgentChatSnapshot(session: SessionId(), repository: RepositoryId(), provider: .claude, status: .idle,
                                         items: [AgentChatItem(id: "u", kind: .user, text: "Hi"), AgentChatItem(id: "a", kind: .assistant, text: "Hello")]))
        surface.needsLayout = true
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(surface.feedback.isDescendant(of: surface.panelDocument), "The notice ends the conversation")
        XCTAssertFalse(surface.feedback.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(all(surface).contains { $0 is GlassView && $0.isDescendant(of: surface.transcript) }, "No glass in the conversation")
    }

    func testChangingTheModelOrEffortWhileAgentsRunAppliesAtOnce() async throws {
        _ = NSApplication.shared
        let session = SessionId(), repository = RepositoryId()
        var snapshot = AgentChatSnapshot(session: session, repository: repository, provider: .claude, providerSession: "p",
                                         status: .idle, revision: 2)
        snapshot.subagents = [AgentSubagent(id: "a", description: "Audit", background: true)]
        let pane = AgentPaneController(session: session, repository: repository, provider: .claude) { _ in snapshot }
        defer { pane.dispose() }
        pane.refresh()
        try await wait { pane.snapshot != nil }
        // The model and effort change live: nothing restarts, so nothing asks first.
        pane.selectModel(provider: .claude, model: "claude-opus-5-5")
        XCTAssertEqual(pane.selection.model, "claude-opus-5-5")
        XCTAssertNil(pane.surface.window?.attachedSheet)
    }

    func testSwitchingAnEstablishedConversationToAnotherProviderAsksFirst() async throws {
        _ = NSApplication.shared
        let session = SessionId(), repository = RepositoryId()
        let snapshot = AgentChatSnapshot(session: session, repository: repository, provider: .claude, providerSession: "p",
                                         status: .idle, revision: 2, items: [AgentChatItem(kind: .user, text: "Hi")])
        let pane = AgentPaneController(session: session, repository: repository, provider: .claude) { _ in snapshot }
        defer { pane.dispose() }
        var asked: [String] = []
        var answer = false
        pane.confirmProviderHandoff = { provider in asked.append(provider); return answer }
        pane.refresh()
        try await wait { pane.snapshot != nil }
        pane.selectModel(provider: .claude, model: "claude-opus-5-5")
        try await wait { pane.selection.model == "claude-opus-5-5" }
        XCTAssertTrue(asked.isEmpty, "Another model of the same provider carries on without a handoff")
        pane.selectModel(provider: .codex, model: "gpt-6.1-sol")
        try await wait { !asked.isEmpty }
        XCTAssertEqual(asked, ["Codex"])
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(pane.selection.provider, .claude, "Cancelling keeps the provider")
        answer = true
        pane.selectModel(provider: .codex, model: "gpt-6.1-sol")
        try await wait { pane.selection.provider == .codex }
        pane.selectModel(provider: .codex, model: "gpt-6.1-luna")
        try await wait { pane.selection.model == "gpt-6.1-luna" }
        XCTAssertEqual(asked.count, 2, "Once switched, other models of the new provider don't ask again")
    }

    func testTurnTheAgentBeganItselfReadsAsANoteNotAPrompt() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        let anchor = AgentChatItem(id: "auto", kind: .user, text: "Background agent “Audit” finished",
                                   workContext: .init(itemType: AgentChatItem.providerTurnType))
        let items = [AgentChatItem(id: "u", kind: .user, text: "Launch it"),
                     AgentChatItem(id: "a1", kind: .assistant, text: "Launched."),
                     anchor,
                     AgentChatItem(id: "a2", kind: .assistant, text: "It finished.", isComplete: false)]
        document.update(items, omittedCount: 0, turns: [AgentChatTurn(userItemID: "u", startedAt: Date(), completedAt: Date(), status: .idle),
                                                        AgentChatTurn(userItemID: "auto", startedAt: Date())])
        document.reflow(viewportWidth: 700)
        XCTAssertTrue(document.subviews.contains { ($0 as? AgentAutomaticTurnRow)?.titleText == "Background agent “Audit” finished" })
        XCTAssertNotNil(document.frameForEntry("working:auto"), "The agent's own turn shows the working line")
        XCTAssertEqual(AgentPromptNavigation.entries(items).map(\.id), ["u"])
    }
}

/// Reverting a turn from the changed-files card.
@MainActor
final class AgentRevertPaneTests: XCTestCase {
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Condition not met")
    }

    func testRevertConfirmsThenAsksAgainForFilesChangedSince() async throws {
        _ = NSApplication.shared
        let session = SessionId(), repository = RepositoryId()
        let snapshot = AgentChatSnapshot(session: session, repository: repository, provider: .claude, status: .idle, revision: 2)
        let pane = AgentPaneController(session: session, repository: repository, provider: .claude) { _ in snapshot }
        defer { pane.dispose() }
        var asked: [String] = []
        pane.confirmDestructive = { title, _, _ in asked.append(title); return true }
        var requests: [AgentConversationRequest] = []
        pane.conversationRequest = { request in
            if case .readSince = request { return .notADelta }
            requests.append(request)
            guard case .revert(_, _, _, let force) = request else { throw ModelError("unexpected") }
            return .revert(force ? AgentRevertReply(reverted: ["a.swift", "b.swift"]) : AgentRevertReply(conflicts: ["b.swift"]))
        }
        let checkpoint = AgentTurnCheckpoint(id: UUID().uuidString, files: [.init(path: "a.swift", additions: 1, deletions: 0),
                                                                            .init(path: "b.swift", additions: 2, deletions: 1)],
                                             totalFiles: 2, additions: 3, deletions: 1)
        pane.revertTurn(checkpoint, paths: nil)
        try await wait { pane.notice?.text == "Reverted 2 files." }
        XCTAssertEqual(asked, ["Revert 2 files?", "1 file changed after this turn"])
        XCTAssertEqual(requests, [.revert(session: session, checkpoint: checkpoint.id, paths: nil, force: false),
                                  .revert(session: session, checkpoint: checkpoint.id, paths: nil, force: true)])

        asked = []
        requests = []
        pane.confirmDestructive = { title, _, _ in asked.append(title); return false }
        pane.revertTurn(checkpoint, paths: ["a.swift"])
        try await wait { asked == ["Revert “a.swift”?"] }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(requests.isEmpty, "Cancelling sends nothing")
    }

    func testChangedFilesCardOffersRevertForTheTurnAndEachFile() throws {
        let row = AgentChangedFilesRow(frame: NSRect(x: 0, y: 0, width: 600, height: 120))
        var reverted: [String]??
        row.onRevert = { _, paths in reverted = paths }
        row.checkpoint = AgentTurnCheckpoint(id: UUID().uuidString, files: [.init(path: "a.swift", additions: 1, deletions: 0)],
                                             totalFiles: 1, additions: 1, deletions: 0)
        row.layoutRow(width: 600)
        let button = try XCTUnwrap(row.subviews.compactMap { $0 as? PillButton }.first { $0.title == "Revert" })
        XCTAssertFalse(button.isHidden)
        button.perform()
        XCTAssertEqual(reverted, .some(nil))
        let file = try XCTUnwrap(row.subviews.compactMap { $0 as? PillButton }.first { $0.menu != nil })
        let item = try XCTUnwrap(file.menu?.items.first { $0.title == "Revert File…" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertEqual(reverted, .some(["a.swift"]))
    }
}

@MainActor
final class AgentForkPaneTests: XCTestCase {
    func testForkFromHereOpensTheForkBesideAndOnlyClaudeOffersIt() async throws {
        _ = NSApplication.shared
        let session = SessionId(), repository = RepositoryId()
        let snapshot = AgentChatSnapshot(session: session, repository: repository, provider: .claude, status: .idle, revision: 2,
                                         items: [.init(id: "u1", kind: .user, text: "First"), .init(id: "a1", kind: .assistant, text: "Done")])
        let pane = AgentPaneController(session: session, repository: repository, provider: .claude) { _ in snapshot }
        defer { pane.dispose() }
        var shown: AgentChatSnapshot?
        pane.showConversation = { shown = $0 }
        var asked: AgentConversationRequest?
        pane.conversationRequest = { request in
            asked = request
            guard case .fork(let id, _, _, _) = request else { throw ModelError("unexpected") }
            return .forked(AgentChatSnapshot(session: id, repository: repository, provider: .claude))
        }
        pane.fork(before: snapshot.items[0])
        for _ in 0..<200 where shown == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard case .fork(let id, let from, _, let at)? = asked else { return XCTFail("No fork request") }
        XCTAssertEqual(from, session)
        XCTAssertEqual(at, "u1")
        XCTAssertEqual(shown?.session, id)

        let document = AgentTranscriptDocument(frame: .zero)
        document.onForkPrompt = { _ in }
        func forkButtonShown(_ provider: AgentChatProvider) -> Bool {
            document.provider = provider
            document.update(snapshot.items, omittedCount: 0)
            document.reflow(viewportWidth: 700)
            let row = document.subviews.compactMap { $0 as? AgentMessageRow }.first { $0.assistantItem == nil }
            return row.map { all($0).contains { ($0 as? NSButton)?.accessibilityLabel() == "Fork from here" && !$0.isHidden } } ?? false
        }
        XCTAssertTrue(forkButtonShown(.claude))
        XCTAssertFalse(forkButtonShown(.codex), "Codex forks only whole threads")
    }

    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
}

@MainActor
final class AgentDiffEditorTests: XCTestCase {
    func testDiffWindowOpensTheFileAtItsFirstChangedLine() async throws {
        _ = NSApplication.shared
        let checkpoint = UUID().uuidString
        let window = AgentCheckpointDiffWindow(session: SessionId(), checkpoint: checkpoint, path: "a.swift", theme: .shared) { request in
            .init(checkpoint: checkpoint, files: [.init(path: "a.swift", additions: 1, deletions: 1)], totalFiles: 1, path: request.path,
                  diff: request.path == nil ? nil : AgentToolDiff.parse("@@ -10,2 +10,2 @@\n context\n-old\n+new"))
        }
        defer { window.close() }
        var opened: (String, Int?)?
        window.onOpenFile = { opened = ($0, $1) }
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let button = try XCTUnwrap(all(try XCTUnwrap(window.window?.contentView)).compactMap { $0 as? PillButton }.first { $0.title == "Open in Editor" })
        XCTAssertFalse(button.isHidden)
        for _ in 0..<300 {
            button.perform()
            if opened?.1 != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(opened?.0, "a.swift")
        XCTAssertEqual(opened?.1, 10)
    }
}
