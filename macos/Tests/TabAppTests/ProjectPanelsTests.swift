import AppKit
import TabCore
import TabProtocol
import XCTest
@testable import TabApp

@MainActor
final class ProjectPanelsTests: XCTestCase {
    private func model() throws -> AppModel {
        _ = NSApplication.shared
        return AppModel(dirs: try ModelFixtures.profile())
    }

    /// A project as its server describes it, decoded the way `state.json` is.
    private func project() throws -> Repository {
        let json = """
        {"id":"\(RepositoryId())","name":"Launch","serverId":"\(ServerId.local)","directory":"/tmp/launch","kind":"project"}
        """
        return try JSONDecoder().decode(Repository.self, from: Data(json.utf8))
    }

    private func thread(_ title: String, status: AgentChatStatus, attention: AgentAttention.Reason? = nil,
                        note: String? = nil, model: String? = nil, turns: Int = 0,
                        archived: Bool = false) -> ProjectThread {
        ProjectThread(id: SessionId(), title: title, provider: .claude, model: model, status: status,
                      attention: attention, note: note, turnCount: turns, archived: archived)
    }

    // MARK: Registry

    func testRegistryMakesEveryProjectPanelAndNothingElse() throws {
        let model = try model()
        for id in ProjectPanelRegistry.panelIds {
            let panel = try XCTUnwrap(ProjectPanelRegistry.makePanel(id: id, model: model, callbacks: ProjectPanelCallbacks()))
            XCTAssertEqual(panel.panelId, id)
        }
        XCTAssertTrue(ProjectPanelRegistry.makePanel(id: "project-threads", model: model, callbacks: ProjectPanelCallbacks())
            is ProjectThreadsPanelContent)
        XCTAssertNil(ProjectPanelRegistry.makePanel(id: "project-context", model: model, callbacks: ProjectPanelCallbacks()),
                     "Context is part of the Project tab")
        XCTAssertTrue(ProjectPanelRegistry.makePanel(id: "project-settings", model: model, callbacks: ProjectPanelCallbacks())
            is ProjectSettingsPanelContent)
        XCTAssertNil(ProjectPanelRegistry.makePanel(id: "files", model: model, callbacks: ProjectPanelCallbacks()))
        XCTAssertNil(ProjectPanelRegistry.makePanel(id: "", model: model, callbacks: ProjectPanelCallbacks()))
    }

    func testIconCatalogResolvesChoicesAndFallsBackToLayers() {
        XCTAssertEqual(ProjectIconCatalog.choices.count, 12)
        XCTAssertEqual(Set(ProjectIconCatalog.choices.map(\.id)).count, 12)
        for choice in ProjectIconCatalog.choices {
            XCTAssertEqual(ProjectIconCatalog.icon(for: choice.id), choice.icon)
            XCTAssertNotNil(choice.icon.image(size: 16), "\(choice.id) has no glyph")
        }
        XCTAssertEqual(ProjectIconCatalog.icon(for: "brain"), .brain)
        XCTAssertEqual(ProjectIconCatalog.icon(for: nil), .layers)
        XCTAssertEqual(ProjectIconCatalog.icon(for: "🚀"), .layers)
        XCTAssertEqual(ProjectIconCatalog.icon(for: ""), .layers)
    }

    // MARK: Lifecycle

    func testPanelsSurviveProjectChangesAndShowingWithoutAServer() throws {
        let model = try model()
        let project = try project()
        for id in ProjectPanelRegistry.panelIds {
            let panel = try XCTUnwrap(ProjectPanelRegistry.makePanel(id: id, model: model, callbacks: ProjectPanelCallbacks()))
            panel.view.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
            panel.currentRepositoryDidChange(nil)
            panel.didShow()
            panel.currentRepositoryDidChange(project)
            panel.view.layoutSubtreeIfNeeded()
            panel.currentRepositoryDidChange(nil)
            panel.didHide()
            panel.didShow()
            panel.focusContent()
            panel.didHide()
        }
    }

    func testPanelsShowNoProjectForAnOrdinaryFolder() throws {
        let model = try model()
        let threads = ProjectThreadsPanelContent(model: model, callbacks: ProjectPanelCallbacks())
        threads.currentRepositoryDidChange(model.currentRepository)
        XCTAssertNil(threads.target)
        XCTAssertEqual(threads.messageText, "No project open")
        let settings = ProjectSettingsPanelContent(model: model, callbacks: ProjectPanelCallbacks())
        settings.currentRepositoryDidChange(nil)
        XCTAssertEqual(settings.messageText, "No project open")

        let project = try project()
        threads.currentRepositoryDidChange(project)
        XCTAssertEqual(threads.target?.id, project.id)
        XCTAssertEqual(threads.messageText, "Loading…")
    }

    // MARK: Threads

    func testThreadGroupsArchiveAndSearch() {
        let working = thread("Fix login bug", status: .working, model: "opus")
        let waiting = thread("Write release notes", status: .waiting, attention: .needsApproval)
        let failed = thread("Migrate database", status: .failed, attention: .failed)
        let finished = thread("Refactor parser", status: .idle, attention: .finished, turns: 2)
        let done = thread("Update icons", status: .idle, note: "Shipped the new set", turns: 3)
        let old = thread("Old spike", status: .idle, turns: 1, archived: true)
        let all = [working, waiting, failed, finished, done, old]

        let listed = ProjectThreadPresentation.filter(all, archived: false, query: "")
        XCTAssertEqual(listed, [working, waiting, failed, finished, done])
        XCTAssertEqual(ProjectThreadPresentation.filter(all, archived: true, query: ""), [old])
        let groups = ProjectThreadPresentation.groups(listed)
        XCTAssertEqual(groups.map(\.group), [.needsYou, .working, .idle])
        XCTAssertEqual(groups.map(\.threads), [[waiting, failed], [working], [finished, done]],
                       "a finished reply isn't something the person has to act on")
        XCTAssertEqual(ProjectThreadPresentation.groups([done]).map(\.group), [.idle], "empty sections are left out")
        XCTAssertEqual(ProjectThreadPresentation.filter(all, archived: false, query: "  LOGIN "), [working])
        XCTAssertEqual(ProjectThreadPresentation.filter(all, archived: false, query: "new set"), [done])
        XCTAssertEqual(ProjectThreadPresentation.filter(all, archived: false, query: "opus"), [working])
        XCTAssertEqual(ProjectThreadPresentation.filter(all, archived: true, query: "icons"), [])
    }

    func testThreadStatusAndDetail() {
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", status: .working)), .working)
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", status: .waiting)), .attention)
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", status: .idle, attention: .finished)), .none)
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", status: .idle, attention: .finished, turns: 2)), .done)
        XCTAssertFalse(ProjectThreadPresentation.needsYou(thread("a", status: .idle, attention: .finished, turns: 2)))
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", status: .idle, attention: .needsInput)), .attention)
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", status: .idle, attention: .needsApproval)), .attention)
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", status: .idle, attention: .failed)), .failed)
        XCTAssertTrue(ProjectThreadPresentation.needsYou(thread("a", status: .idle, attention: .needsInput)))
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", status: .failed)), .failed)
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", status: .idle, turns: 1)), .done)
        XCTAssertEqual(ProjectThreadPresentation.mark(thread("a", status: .idle)), .none)

        XCTAssertEqual(ProjectThreadPresentation.detail(thread("a", status: .waiting, attention: .needsApproval)),
                       "Waiting for approval")
        XCTAssertEqual(ProjectThreadPresentation.detail(thread("a", status: .waiting, attention: .needsInput)),
                       "Waiting for answer")
        XCTAssertEqual(ProjectThreadPresentation.detail(thread("a", status: .failed)), "Failed")
        XCTAssertEqual(ProjectThreadPresentation.detail(thread("a", status: .working, note: "Running tests")), "Running tests")
        XCTAssertEqual(ProjectThreadPresentation.detail(thread("a", status: .waiting, attention: .needsInput, note: "Which icon?")),
                       "Waiting for answer · Which icon?")
        XCTAssertEqual(ProjectThreadPresentation.detail(thread("a", status: .idle, model: "gpt-5")), "Not started")
        XCTAssertEqual(ProjectThreadPresentation.detail(thread("a", status: .idle, turns: 2)), "Done")
        var quiet = thread("a", status: .working, note: "Running tests")
        quiet.stalledSince = Date()
        XCTAssertTrue(ProjectThreadPresentation.detail(quiet).hasPrefix("No activity since "))
        XCTAssertTrue(ProjectThreadPresentation.detail(quiet).hasSuffix(" · Running tests"))
        quiet.status = .idle
        XCTAssertEqual(ProjectThreadPresentation.detail(quiet), "Running tests")
        // What Tab does with a thread counts as work, though its agent rests.
        var queued = thread("a", status: .idle)
        queued.phase = .queued
        queued.latest = "After Build"
        XCTAssertEqual(ProjectThreadPresentation.detail(queued), "Queued · After Build")
        XCTAssertEqual(ProjectThreadPresentation.mark(queued), .none)
        XCTAssertEqual(ProjectThreadGroup.of(queued), .working)
        var checking = thread("a", status: .idle, turns: 1)
        checking.phase = .checking
        XCTAssertEqual(ProjectThreadPresentation.detail(checking), "Checking its work")
        XCTAssertEqual(ProjectThreadPresentation.mark(checking), .working)
        XCTAssertEqual(ProjectThreadPresentation.meta(thread("a", status: .idle, model: "gpt-5"), lane: "fix in api"), "GPT-5 · fix in api")
        XCTAssertEqual(ProjectThreadPresentation.count(1), "1 thread")
        XCTAssertEqual(ProjectThreadPresentation.count(3), "3 threads")
        XCTAssertEqual(ProjectThreadsPanelContent.title(from: "Fix the build\nthen run tests"), "Fix the build")
    }

    func testThreadRowsShowTheStepModelAndWhatTheThreadRuns() throws {
        var working = thread("a", status: .working, note: "Porting the parser", model: "opus")
        working.resolvedModel = "claude-opus-5-6"
        working.latest = "Editing Parser.swift"
        XCTAssertEqual(ProjectThreadPresentation.step(working), "Editing Parser.swift")
        XCTAssertEqual(ProjectThreadPresentation.meta(working, lane: nil), "Opus 5.6")
        let theme = AppTheme(systemIsDark: true)
        let row = ProjectThreadRow(entry: .init(thread: working), theme: theme)
        XCTAssertEqual(row.detailText, "Porting the parser")
        XCTAssertEqual(row.stepText, "Editing Parser.swift")
        XCTAssertTrue(row.subtaskRows.isEmpty)

        // The server lists a thread as idle while its background agents run; its activity says otherwise.
        var idle = working
        idle.status = .idle
        let agent = AgentActivity(session: idle.id, repository: RepositoryId(), provider: .claude, state: .working, workingSince: 1_000,
                                  subtasks: [AgentSubtask(id: "1", title: "Review the parser"),
                                             AgentSubtask(id: "2", title: "swift test", shell: true, command: "swift test")])
        let live = idle.live(agent)
        XCTAssertEqual(live.status, .working)
        XCTAssertEqual(ProjectThreadGroup.of(live), .working)
        row.entry = .init(thread: live, subtasks: ActivityCardData.subtasks(of: agent))
        XCTAssertEqual(row.subtaskRows.count, 2)

        working.note = nil
        XCTAssertEqual(ProjectThreadPresentation.detail(working), "Editing Parser.swift")
        XCTAssertNil(ProjectThreadPresentation.step(working), "the step isn't said twice")
    }

    func testThreadMenuOffersStopOnlyWhileRunning() throws {
        let panel = ProjectThreadsPanelContent(model: try model(), callbacks: ProjectPanelCallbacks())
        let running = panel.menu(for: thread("a", status: .working)).items.map(\.title)
        XCTAssertEqual(running, ["Open Thread", "Stop Thread"])
        let idle = panel.menu(for: thread("a", status: .idle)).items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(idle, ["Open Thread", "Archive Thread", "Delete Thread"])
        let archived = panel.menu(for: thread("a", status: .idle, archived: true)).items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(archived, ["Open Thread", "Unarchive Thread", "Delete Thread"])
    }

    func testLaneThreadsShowTheirLaneAndOfferMergeAndCleanup() throws {
        let api = RepositoryId(), web = RepositoryId()
        let lanes = [
            ProjectLane(repository: api, worktree: RepositoryId(), name: "invoice", directory: "/w/api", branch: "invoice",
                        base: "main", owned: true),
            ProjectLane(repository: web, worktree: RepositoryId(), name: "invoice", directory: "/w/web", branch: "invoice",
                        base: "main", owned: true),
        ]
        let laned = ProjectThread(id: SessionId(), title: "Invoices", provider: .claude, status: .idle, turnCount: 1,
                                  lanes: lanes)
        let names = [api: "api", web: "web"]
        XCTAssertEqual(ProjectThreadPresentation.lane(laned, repositoryName: { names[$0] }), "invoice in api, web")
        XCTAssertNil(ProjectThreadPresentation.lane(thread("a", status: .idle), repositoryName: { names[$0] }))
        XCTAssertEqual(ProjectThreadPresentation.filter([laned], archived: false, query: "invoice"), [laned])

        let panel = ProjectThreadsPanelContent(model: try model(), callbacks: ProjectPanelCallbacks())
        let idle = panel.menu(for: laned).items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(idle, ["Open Thread", "Open Lane", "Merge Lane", "Merge and Remove Worktrees", "Remove Worktrees…",
                              "Archive Thread", "Delete Thread"])
        var running = laned
        running.status = .working
        XCTAssertEqual(panel.menu(for: running).items.map(\.title), ["Open Thread", "Open Lane", "Stop Thread"],
                       "a lane at work isn't merged or removed under it")

        XCTAssertEqual(ProjectThreadPresentation.mergeSummary([
            ProjectMergeOutcome(repository: api, name: "api", base: "main", result: .merged),
            ProjectMergeOutcome(repository: web, name: "web", base: "main", result: .upToDate),
        ]).text, "Merged api into main.")
        let conflict = ProjectThreadPresentation.mergeSummary([
            ProjectMergeOutcome(repository: api, name: "api", result: .conflicts, files: ["a", "b", "c", "d"]),
            ProjectMergeOutcome(repository: web, name: "web", result: .blocked),
        ])
        XCTAssertEqual(conflict.text, "Nothing merged: api conflicts in a, b, c….")
        XCTAssertTrue(conflict.failed)
    }

    func testComposerStartsThreadsThatDontReportBackUnlessAsked() throws {
        _ = NSApplication.shared
        let project = ProjectId()
        let api = RepositoryId(), web = RepositoryId()
        let composer = ProjectThreadComposer(theme: try model().theme, repositories: [(api, "api"), (web, "web")])
        _ = composer.view
        XCTAssertEqual(composer.wherePopup.itemTitles, ["Project folder", "api", "web"])

        var draft = composer.draft
        draft.prompt = "Fix the build"
        let plain = try draft.request(project: project)
        XCTAssertEqual(plain.reportToCoordinator, false, "a thread the person starts reports to them, not the coordinator")
        XCTAssertEqual(plain.repositories, [])
        XCTAssertNil(plain.worktree)

        composer.branchField.stringValue = "ignored"
        XCTAssertNil(composer.draft.branch, "a branch counts only in a linked repository")
        composer.selectRepository(web)
        composer.branchField.stringValue = "  invoice-page "
        composer.reportCheckbox.state = .on
        draft = composer.draft
        draft.prompt = "Build the invoice page"
        let laned = try draft.request(project: project)
        XCTAssertEqual(laned.repositories, [web])
        XCTAssertEqual(laned.worktree, "invoice-page")
        XCTAssertEqual(laned.reportToCoordinator, true)

        composer.branchField.stringValue = ""
        draft = composer.draft
        draft.prompt = "Look around"
        let inPlace = try draft.request(project: project)
        XCTAssertEqual(inPlace.repositories, [web])
        XCTAssertNil(inPlace.worktree, "no branch works in the repository as it is")

        draft.branch = "bad branch"
        XCTAssertThrowsError(try draft.request(project: project))
        composer.selectRepository(nil)
        XCTAssertNil(composer.draft.repository)
    }

    func testInboxShowsArchivedThreadsInPlaceOfTheOthers() throws {
        let panel = ProjectThreadsPanelContent(model: try model(), callbacks: ProjectPanelCallbacks())
        XCTAssertFalse(panel.showsArchived)
        panel.toggleArchived()
        XCTAssertTrue(panel.showsArchived)
        XCTAssertTrue(panel.shownThreads.isEmpty)
        panel.toggle(.working)
        XCTAssertEqual(panel.collapsed, [.working])
    }

    // MARK: Context

    func testMemoryNamesAndPreviews() {
        XCTAssertEqual(ProjectContextRules.memoryName("decisions"), "decisions.md")
        XCTAssertEqual(ProjectContextRules.memoryName("  plan.txt "), "plan.txt")
        XCTAssertNil(ProjectContextRules.memoryName(""))
        XCTAssertNil(ProjectContextRules.memoryName("MEMORY"))
        XCTAssertNil(ProjectContextRules.memoryName("../escape"))
        XCTAssertNil(ProjectContextRules.memoryName(".hidden"))
        XCTAssertNil(ProjectContextRules.memoryName("a/b"))

        XCTAssertEqual(ProjectContextRules.preview(""), "Empty")
        XCTAssertEqual(ProjectContextRules.preview("\n\n# Goals\n- ship"), "Goals")
        XCTAssertEqual(ProjectContextRules.text(Data("hello".utf8)), "hello")
        XCTAssertNil(ProjectContextRules.text(Data([0x68, 0x00, 0x69])))
        XCTAssertNil(ProjectContextRules.text(Data([0xFF, 0xFE, 0xFD])))
    }

    func testCoordinatorAutoResetChoicesAndUpdates() {
        let project = ProjectId()
        XCTAssertEqual(ProjectModelRules.autoResetChoices(current: nil), [nil, 150_000, 200_000, 300_000, 500_000])
        XCTAssertEqual(ProjectModelRules.autoResetChoices(current: 250_000), [nil, 150_000, 200_000, 250_000, 300_000, 500_000])
        XCTAssertEqual(ProjectModelRules.autoResetTitle(nil), "Off")
        XCTAssertEqual(ProjectModelRules.autoResetTitle(200_000), "200k tokens")
        XCTAssertEqual(ProjectModelRules.autoResetTitle(1_000_000), "1M tokens")
        let enable = ProjectModelRules.autoResetUpdate(project, tokens: 200_000)
        XCTAssertEqual(enable.coordinatorAutoResetTokens, 200_000)
        XCTAssertFalse(enable.clearCoordinatorAutoResetTokens)
        let disable = ProjectModelRules.autoResetUpdate(project, tokens: nil)
        XCTAssertNil(disable.coordinatorAutoResetTokens)
        XCTAssertTrue(disable.clearCoordinatorAutoResetTokens)
    }

    func testContextFooterTitleShowsTotalSize() {
        let config = ProjectConfig(project: ProjectId(), name: "Launch")
        XCTAssertEqual(ProjectContextRules.footerTitle(nil), "Project")
        XCTAssertEqual(ProjectContextRules.footerTitle(ProjectSnapshot(revision: 1, config: config)), "Project")
        let title = ProjectContextRules.footerTitle(ProjectSnapshot(revision: 1, config: config, totalBytes: 42_000))
        XCTAssertTrue(title.hasPrefix("Project · "), title)
        XCTAssertTrue(title.contains("42"), title)
    }

    func testDocumentsEditOnlyMemory() {
        XCTAssertTrue(ProjectContextDocument.mainMemory.isEditable)
        XCTAssertEqual(ProjectContextDocument.mainMemory.name, "MEMORY.md")
        XCTAssertTrue(ProjectContextDocument.memory("a.md").isEditable)
        XCTAssertFalse(ProjectContextDocument.contextFile("spec.pdf").isEditable)
    }

    // MARK: Settings

    func testModelRulesPickProvidersAndBuildUpdates() {
        var custom = AgentProviderConfig(id: "claude-work", kind: .claude, name: "Claude Work")
        custom.enabled = true
        var disabled = AgentProviderConfig(id: "codex", kind: .codex)
        disabled.enabled = false
        let state = AgentProvidersState(settings: AgentProviderSettings(providers: [.builtIn(.claude), custom, disabled]))
        let choices = ProjectModelRules.providers(state)
        XCTAssertEqual(choices.map(\.id), ["claude", "claude-work"])
        XCTAssertEqual(ProjectModelRules.selected(choices, kind: .claude, id: "claude-work")?.title, "Claude Work")
        XCTAssertEqual(ProjectModelRules.selected(choices, kind: .claude, id: nil)?.id, "claude")
        XCTAssertNil(ProjectModelRules.selected(choices, kind: nil, id: nil))

        let project = RepositoryId()
        let pick = ProjectModelRules.providerUpdate(project, role: .threads, choice: choices[1])
        XCTAssertEqual(pick.threadProvider, .claude)
        XCTAssertEqual(pick.threadProviderID, "claude-work")
        XCTAssertTrue(pick.clearThreadModel)
        XCTAssertNil(pick.coordinatorProvider)

        let cleared = ProjectModelRules.providerUpdate(project, role: .coordinator, choice: nil)
        XCTAssertTrue(cleared.clearCoordinatorProvider)
        XCTAssertNil(cleared.coordinatorProvider)

        XCTAssertEqual(ProjectModelRules.modelUpdate(project, role: .coordinator, model: "opus").coordinatorModel, "opus")
        XCTAssertTrue(ProjectModelRules.modelUpdate(project, role: .coordinator, model: nil).clearCoordinatorModel)

        let reset = ProjectModelRules.effortUpdates(project, role: .coordinator, model: "opus", effort: nil)
        XCTAssertEqual(reset.count, 2)
        XCTAssertTrue(reset[0].clearCoordinatorModel)
        XCTAssertEqual(reset[1].coordinatorModel, "opus")
        XCTAssertEqual(ProjectModelRules.effortUpdates(project, role: .threads, model: nil, effort: .high).first?.threadEffort, .high)

        let models = [AgentModelDescriptor(id: "a", title: "A", reasoningEfforts: [.low]),
                      AgentModelDescriptor(id: "b", title: "B", reasoningEfforts: [.medium, .high], isDefault: true)]
        XCTAssertEqual(ProjectModelRules.efforts(models, model: "a"), [.low])
        XCTAssertEqual(ProjectModelRules.efforts(models, model: nil), [.medium, .high])
    }

    func testRoutingRulesSetTheThresholdAndProfileOverrides() {
        XCTAssertEqual(ProjectModelRules.thresholds(current: 90), [70, 80, 90, 95, 100])
        XCTAssertEqual(ProjectModelRules.thresholds(current: 85), [70, 80, 85, 90, 95, 100], "a custom value stays choosable")

        let routing = ProjectModelRouting.dynamicDefault
        let lowered = ProjectModelRules.routing(routing, threshold: 70)
        XCTAssertEqual(lowered.softUsageThreshold, 70)
        XCTAssertEqual(lowered.mode, routing.mode, "only the threshold changes")

        let codex = ProjectProviderChoice(id: "codex-work", kind: .codex, title: "Codex Work")
        let deep = ProjectModelRules.routing(lowered, profile: .deep, choice: codex)
        XCTAssertEqual(deep.profiles["deep"], [ProjectModelTarget(provider: .codex, providerID: "codex-work")])
        XCTAssertEqual(deep.softUsageThreshold, 70)
        XCTAssertNoThrow(try deep.validate())
        XCTAssertEqual(ProjectModelRules.profileChoice(deep, profile: .deep, choices: [codex]), codex)
        XCTAssertNil(ProjectModelRules.profileChoice(deep, profile: .fast, choices: [codex]))

        let automatic = ProjectModelRules.routing(deep, profile: .deep, choice: nil)
        XCTAssertNil(automatic.profiles["deep"])
        XCTAssertTrue(automatic.profiles.isEmpty)
    }

    func testModelPopupsAlwaysOfferDefaultProviderToClearSelection() {
        let popups = ProjectModelPopups()
        let choices = [ProjectProviderChoice(id: "claude", kind: .claude, title: "Claude")]
        popups.update(providers: choices, selected: nil, models: [], model: nil, efforts: [], effort: nil)
        XCTAssertEqual(popups.providerPopup.itemTitles, ["Default", "Claude"])
        XCTAssertFalse(popups.modelPopup.isEnabled)

        let models = [AgentModelDescriptor(id: "opus", title: "Opus", reasoningEfforts: [.high])]
        popups.update(providers: choices, selected: choices[0], models: models, model: "sonnet",
                      efforts: [.high], effort: nil)
        XCTAssertEqual(popups.providerPopup.itemTitles, ["Default", "Claude"])
        XCTAssertEqual(popups.providerPopup.titleOfSelectedItem, "Claude")
        XCTAssertEqual(popups.modelPopup.itemTitles, ["Default", "Opus", "Sonnet"])
        XCTAssertEqual(popups.modelPopup.titleOfSelectedItem, "Sonnet")
        XCTAssertEqual(popups.effortPopup.itemTitles, ["Default", "High"])
    }

    func testThreadPopupsOfferAutoAndReportItsChoice() {
        let popups = ProjectModelPopups()
        let choices = [ProjectProviderChoice(id: "claude", kind: .claude, title: "Claude"),
                       ProjectProviderChoice(id: "codex", kind: .codex, title: "Codex")]
        var autos: [Bool] = []
        var picked: [String] = []
        popups.onAuto = { autos.append($0) }
        popups.onProvider = { picked.append($0?.id ?? "default") }

        popups.update(providers: choices, selected: choices[0], models: [], model: nil, efforts: [], effort: nil, auto: true)
        XCTAssertEqual(popups.providerPopup.itemTitles, ["Auto", "Default", "Claude", "Codex"])
        XCTAssertEqual(popups.providerPopup.titleOfSelectedItem, "Auto")
        XCTAssertFalse(popups.modelPopup.isEnabled)
        XCTAssertFalse(popups.effortPopup.isEnabled)

        popups.providerPopup.selectItem(at: 3)
        _ = popups.providerPopup.target?.perform(popups.providerPopup.action, with: popups.providerPopup)
        XCTAssertEqual(picked, ["codex"], "a provider below Auto maps to its own choice")

        popups.update(providers: choices, selected: nil, models: [], model: nil, efforts: [], effort: nil, auto: false)
        XCTAssertEqual(popups.providerPopup.itemTitles, ["Auto", "Default", "Claude", "Codex"])
        XCTAssertEqual(popups.providerPopup.titleOfSelectedItem, "Default")
        popups.providerPopup.selectItem(at: 0)
        _ = popups.providerPopup.target?.perform(popups.providerPopup.action, with: popups.providerPopup)
        popups.providerPopup.selectItem(at: 1)
        _ = popups.providerPopup.target?.perform(popups.providerPopup.action, with: popups.providerPopup)
        XCTAssertEqual(autos, [true], "Default turns Auto off with the provider change, not a second request")
        XCTAssertEqual(picked, ["codex", "default"])
    }

    func testModelPopupsLeaveAChoiceAloneWhenNothingChanged() {
        let popups = ProjectModelPopups()
        let choices = [ProjectProviderChoice(id: "claude", kind: .claude, title: "Claude"),
                       ProjectProviderChoice(id: "codex", kind: .codex, title: "Codex")]
        popups.update(providers: choices, selected: choices[0], models: [], model: nil, efforts: [], effort: nil)
        let menu = popups.providerPopup.menu
        popups.providerPopup.selectItem(at: 2)
        // A redraw with the same values, as a server push brings, must not rebuild the open menu.
        popups.update(providers: choices, selected: choices[0], models: [], model: nil, efforts: [], effort: nil)
        XCTAssertTrue(popups.providerPopup.menu === menu)
        XCTAssertEqual(popups.providerPopup.titleOfSelectedItem, "Codex")

        popups.forgetShown()
        popups.update(providers: choices, selected: choices[0], models: [], model: nil, efforts: [], effort: nil)
        XCTAssertEqual(popups.providerPopup.titleOfSelectedItem, "Claude", "a refused choice goes back")
        popups.update(providers: choices, selected: choices[1], models: [], model: nil, efforts: [], effort: nil)
        XCTAssertEqual(popups.providerPopup.titleOfSelectedItem, "Codex")
    }
}
