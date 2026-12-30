import ImageIO
import PhotosUI
import TabCommon
import TabConnection
import TabMobileKit
import TabProtocol
import UIKit
import UniformTypeIdentifiers

/// An agent pane: the conversation, and a glass composer riding the keyboard
/// with the task list's progress and running agents in one strip, queued
/// prompts, the agent's question or approval, notices and suggestions floating
/// above it. The conversation scrolls behind all of them.
final class AgentPaneViewController: UIViewController, UICollectionViewDelegate, AgentThreadOpening {
    let controller: AgentChatController
    /// Opens another conversation a reply links to, by its repository and session.
    var onOpenThread: ((RepositoryId, SessionId) -> Void)?
    /// Opens a conversation beside this pane, such as a fork of this one.
    var onOpenBeside: ((AgentChatSnapshot) -> Void)?
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var rows: [String: TranscriptRow] = [:]
    private var order: [String] = []
    /// The turns and step groups that are open.
    private var expandedFolds: Set<String> = []
    /// The steps, thoughts and long messages that are open.
    private var expandedItems: Set<String> = []
    /// Steps shown inside their open group.
    private var nestedSteps: Set<String> = []
    private let composer = AgentComposerView()
    private let panelsScroll = UIScrollView()
    private let panels = UIStackView()
    private let activity = AgentActivityStrip()
    private var taskProgress = AgentTaskProgress()
    private let notice = AgentNoticeView()
    private let question = AgentQuestionView()
    private let questionPrompt = AgentQuestionPromptView()
    private weak var questionSheet: AgentQuestionSheetController?
    private let approval = AgentApprovalView()
    private let queue = AgentQueueView()
    private let suggestions = AgentComposerSuggestionsView()
    private let emptyView = UIContentUnavailableView(configuration: .empty())
    private let latestButton = UIButton(configuration: .glass())
    private let latestBadge = UIView()
    /// What went wrong on this device, such as dictation; the controller's error shows otherwise.
    private var problem: String?
    /// The problem is news rather than a failure, such as files reverted.
    private var problemIsInfo = false
    private var problemRevision: UInt64?
    /// Sent images by attachment id, once loaded.
    private let images = NSCache<NSString, UIImage>()
    private var loadingImages: Set<String> = []
    private var didInitialScroll = false
    private var showsLatest = false
    private var followsEnd = true
    /// Rows arrived below while the reader was scrolled up.
    private var unseenBelow = false
    private var contentSizeObservation: NSKeyValueObservation?
    /// The prompt the previous and next prompt commands last moved to, until the reader scrolls.
    private var navigationPromptID: String?
    private var loadingHistory = false
    /// The row that stays put while earlier messages load above it, and how far below the top it was.
    private var earlierAnchor: (id: String, offset: CGFloat)?
    private var shownLoadingEarlier = false
    /// The `@` or `/` token suggestions are shown for.
    private var suggestionTrigger: AgentComposerTrigger?
    private var suggestionTask: Task<Void, Never>?
    /// The tab's way to open a conversation beside this pane, kept from its menu.
    private var menuOpenBeside: ((AgentChatSnapshot) -> Void)?

    init(controller: AgentChatController) {
        self.controller = controller
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        var list = UICollectionLayoutListConfiguration(appearance: .plain)
        list.showsSeparators = false
        list.backgroundColor = .clear
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: list))
        collectionView.delegate = self
        collectionView.keyboardDismissMode = .interactive
        collectionView.alwaysBounceVertical = true
        collectionView.topEdgeEffect.style = .soft
        collectionView.allowsSelection = true
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        configureDataSource()
        followEnd()

        emptyView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyView)

        composer.translatesAutoresizingMaskIntoConstraints = false
        composer.onAttach = { [weak self] source in self?.pickAttachments(from: source) }
        composer.onPickModel = { [weak self] in
            guard let self, presentedViewController == nil else { return }
            present(ModelPickerViewController(controller: controller).inSheet(), animated: true)
        }
        composer.onProblem = { [weak self] message in self?.showProblem(message) }
        composer.onEditing = { [weak self] text, selection in self?.composerEditing(text, selection: selection) }
        composer.onReturnKey = { [weak self] in self?.suggestions.chooseFirst() ?? false }
        composer.onPasteImages = { [weak self] images in self?.attachPasted(images) }
        view.addSubview(composer)

        // From the top: the task list's progress and running agents, queued prompts,
        // the agent's question or approval, what went wrong, then suggestions for the
        // message. They scroll together when the pane is too short for all of them.
        panels.axis = .vertical
        panels.spacing = 8
        panels.translatesAutoresizingMaskIntoConstraints = false
        for panel in [activity, queue, questionPrompt, question, approval, notice, suggestions] as [UIView] {
            panels.addArrangedSubview(panel)
        }
        panelsScroll.addSubview(panels)
        panelsScroll.clipsToBounds = false
        panelsScroll.showsVerticalScrollIndicator = false
        panelsScroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panelsScroll)
        configurePanels()

        latestButton.configuration?.image = UIImage(systemName: "arrow.down",
                                                    withConfiguration: UIImage.SymbolConfiguration(weight: .semibold))
        latestButton.configuration?.cornerStyle = .capsule
        latestButton.accessibilityLabel = "Scroll to latest"
        latestButton.isHidden = true
        latestButton.translatesAutoresizingMaskIntoConstraints = false
        latestButton.addAction(UIAction { [weak self] _ in
            self?.followsEnd = true
            self?.scrollToBottom(animated: true)
        }, for: .primaryActionTriggered)
        view.addSubview(latestButton)
        // A dot on the button says something below wants the reader.
        latestBadge.backgroundColor = .systemOrange
        latestBadge.layer.cornerRadius = 5
        latestBadge.isHidden = true
        latestBadge.isUserInteractionEnabled = false
        latestBadge.translatesAutoresizingMaskIntoConstraints = false
        latestButton.addSubview(latestBadge)

        // Text keeps a readable measure: full width on a phone, a column on an iPad.
        let readable = ReadableColumn.guide(in: view, margin: 12)
        // The composer rests on the safe area's bottom edge, and keeps a gap above the keyboard.
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        let composerOnSafeArea = composer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        composerOnSafeArea.priority = .defaultHigh
        // The composer and its cards fill the column whatever they hold.
        let composerFills = composer.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -24)
        composerFills.priority = .required - 1
        // As tall as the cards, until the pane is too short and they scroll.
        let panelsFit = panelsScroll.heightAnchor.constraint(equalTo: panels.heightAnchor)
        panelsFit.priority = .defaultHigh - 60
        NSLayoutConstraint.activate([
            composerOnSafeArea,
            composerFills,
            composer.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor),
            composer.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -8),
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            emptyView.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            emptyView.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor, constant: -40),
            emptyView.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -40),
            composer.leadingAnchor.constraint(equalTo: readable.leadingAnchor),
            composer.trailingAnchor.constraint(equalTo: readable.trailingAnchor),
            panelsScroll.leadingAnchor.constraint(equalTo: composer.leadingAnchor),
            panelsScroll.trailingAnchor.constraint(equalTo: composer.trailingAnchor),
            panelsScroll.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -8),
            panelsScroll.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            panels.topAnchor.constraint(equalTo: panelsScroll.contentLayoutGuide.topAnchor),
            panels.bottomAnchor.constraint(equalTo: panelsScroll.contentLayoutGuide.bottomAnchor),
            panels.leadingAnchor.constraint(equalTo: panelsScroll.contentLayoutGuide.leadingAnchor),
            panels.trailingAnchor.constraint(equalTo: panelsScroll.contentLayoutGuide.trailingAnchor),
            panels.widthAnchor.constraint(equalTo: panelsScroll.frameLayoutGuide.widthAnchor),
            panelsFit,
            question.heightAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.heightAnchor, multiplier: 0.5),
            latestButton.trailingAnchor.constraint(equalTo: composer.trailingAnchor),
            latestButton.bottomAnchor.constraint(equalTo: panelsScroll.topAnchor, constant: -12),
            latestButton.widthAnchor.constraint(equalToConstant: 44),
            latestButton.heightAnchor.constraint(equalToConstant: 44),
            latestBadge.widthAnchor.constraint(equalToConstant: 10),
            latestBadge.heightAnchor.constraint(equalToConstant: 10),
            latestBadge.topAnchor.constraint(equalTo: latestButton.topAnchor, constant: 2),
            latestBadge.trailingAnchor.constraint(equalTo: latestButton.trailingAnchor, constant: -2),
        ])
        // The transcript scrolls under the composer, which blurs it as glass does.
        collectionView.contentInset.bottom = 8
        addKeyCommand(UIKeyCommand(title: "Send", action: #selector(sendCommand), input: "\r", modifierFlags: .command))
        addKeyCommand(UIKeyCommand(title: "Plan Mode", action: #selector(planCommand), input: "\t", modifierFlags: .shift))
        addKeyCommand(UIKeyCommand(title: "Find in Conversation", action: #selector(findCommand), input: "f", modifierFlags: .command))
        addKeyCommand(UIKeyCommand(title: "Previous Prompt", action: #selector(previousPromptCommand),
                                   input: UIKeyCommand.inputUpArrow, modifierFlags: [.command, .alternate]))
        addKeyCommand(UIKeyCommand(title: "Next Prompt", action: #selector(nextPromptCommand),
                                   input: UIKeyCommand.inputDownArrow, modifierFlags: [.command, .alternate]))
        // Another text size draws the conversation again, Markdown included.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _: UITraitCollection) in
            self.textSizeChanged()
        }
    }

    @objc private func sendCommand() { composer.sendNow() }
    @objc private func planCommand() { controller.togglePlanMode() }
    @objc private func findCommand() { showFind() }
    @objc private func previousPromptCommand() { navigatePrompt(previous: true) }
    @objc private func nextPromptCommand() { navigatePrompt(previous: false) }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The last row can scroll clear of the topmost floating card.
        let shown = panels.arrangedSubviews.contains { !$0.isHidden }
        let top = shown ? panelsScroll.frame.minY : composer.frame.minY
        let inset = view.bounds.maxY - top - view.safeAreaInsets.bottom + 8
        if collectionView.contentInset.bottom != inset {
            let atBottom = isNearBottom
            collectionView.contentInset.bottom = inset
            collectionView.verticalScrollIndicatorInsets.bottom = inset
            if atBottom { scrollToBottom(animated: false) }
        }
        updateLatestButton()
    }

    /// Offers a way back to the newest message once the reader has scrolled up.
    private func updateLatestButton() {
        let wanted = !order.isEmpty && !isNearBottom
        if !wanted { unseenBelow = false }
        updateLatestBadge()
        guard wanted != showsLatest else { return }
        showsLatest = wanted
        if wanted { latestButton.isHidden = false }
        UIView.animate(withDuration: 0.2) {
            self.latestButton.alpha = wanted ? 1 : 0
            self.latestButton.transform = wanted ? .identity : CGAffineTransform(scaleX: 0.6, y: 0.6)
        } completion: { _ in
            if !self.showsLatest { self.latestButton.isHidden = true }
        }
    }

    /// The dot shows when new rows came in below, or the agent finished or wants an answer.
    private func updateLatestBadge() {
        let wants = unseenBelow || controller.snapshot?.attention != nil
        latestBadge.isHidden = !wants
        latestButton.accessibilityValue = wants ? "New activity below" : nil
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === collectionView else { return }
        if scrollView.isDragging || scrollView.isDecelerating {
            followsEnd = isNearBottom
            navigationPromptID = nil
        }
        updateLatestButton()
        if isNearBottom { markSeenIfRead() }
    }

    /// Rows start at estimated heights and grow as they're drawn, and images
    /// load late: while the reader is at the end, the end stays in view.
    private func followEnd() {
        contentSizeObservation = collectionView.observe(\.contentSize, options: [.old, .new]) { [weak self] _, change in
            guard change.oldValue != change.newValue else { return }
            MainActor.assumeIsolated {
                guard let self, self.followsEnd, self.didInitialScroll, !self.collectionView.isDragging else { return }
                self.scrollToBottom(animated: false)
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        controller.open()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        markSeenIfRead()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        composer.stopDictating()
        controller.close()
    }

    /// A finished conversation the reader has scrolled to the end of on screen stops
    /// asking for them, here and on the Mac.
    private func markSeenIfRead() {
        guard viewIfLoaded?.window != nil, didInitialScroll, isNearBottom,
              view.window?.windowScene?.activationState == .foregroundActive else { return }
        controller.markSeen()
    }

    /// The transcript's rows: the earlier messages loaded above the conversation's own.
    private func currentRows() -> [TranscriptRow] {
        AgentTranscript.rows(controller.transcript ?? controller.snapshot, expanded: expandedFolds,
                             earlierHidden: controller.earlierHidden)
    }

    /// Runs whenever the observed chat changes.
    override func updateProperties() {
        super.updateProperties()
        let snapshot = controller.snapshot
        composer.update(controller)
        apply(currentRows())
        if controller.loadingEarlier != shownLoadingEarlier {
            shownLoadingEarlier = controller.loadingEarlier
            reconfigure(["earlier"])
        }
        if !controller.loadingEarlier { earlierAnchor = nil }
        emptyView.isHidden = snapshot == nil || !controller.isEmptyConversation
        if !emptyView.isHidden { showEmpty(controller.selectedProvider) }
        let enabled = !controller.busy
        let pending = controller.pendingQuestion
        let saved = pending.flatMap { controller.draft.answers[$0.id] }
        // A long form opens in a sheet; the card over the conversation only offers it.
        let long = pending.map(AgentQuestionPromptView.isLong) ?? false
        var changed = question.update(long ? nil : pending, enabled: enabled, saved: saved)
        changed = questionPrompt.show(long ? pending : nil) || changed
        updateQuestionSheet(long ? pending : nil, enabled: enabled, saved: saved)
        let waiting = controller.items.filter { $0.kind == .approval && !$0.isComplete && $0.questionnaire == nil }.count
        let asking = controller.pendingApproval
        changed = approval.update(asking, waiting: waiting, busy: controller.busy,
                                  alwaysTitle: asking.flatMap { AgentApprovalAlways.title($0, provider: controller.provider) })
            || changed
        changed = queue.update(controller.queuedPrompts, paused: controller.queuePaused, enabled: enabled,
                               earlier: controller.earlierQueued(than:)) || changed
        taskProgress.update(controller.transcript ?? snapshot)
        changed = activity.update(tasks: taskProgress.target == nil ? nil : taskProgress.title,
                                  agents: controller.runningSubagents) || changed
        // A problem here lasts until the conversation moves on.
        if snapshot?.revision != problemRevision { problem = nil }
        changed = applyNotice(enabled: enabled) || changed
        if changed { animatePanels() }
        updateLatestBadge()
        markSeenIfRead()
    }

    private func showProblem(_ message: String, info: Bool = false) {
        problem = message
        problemIsInfo = info
        problemRevision = controller.snapshot?.revision
        updateNotice()
    }

    private func updateNotice() {
        if applyNotice(enabled: !controller.busy) { animatePanels() }
    }

    private func applyNotice(enabled: Bool) -> Bool {
        if let message = problem {
            return notice.show(message, isWarning: problemIsInfo)
        }
        if let message = controller.error {
            // A message waiting for the Mac is on its way, not a failure.
            return notice.show(message, isWarning: controller.waitingToSend)
        }
        if let scheduled = controller.scheduledRetry, let when = scheduled.scheduledAt {
            let formatted = DateFormatter.localizedString(from: when, dateStyle: .none, timeStyle: .short)
            let what = controller.autoResume ? "Continues by itself at" : "Scheduled to resume at"
            return notice.show("\(what) \(formatted)", actionTitle: "Cancel Resume", actionEnabled: enabled, isWarning: true)
        }
        if let limit = controller.rateLimitStop, let resets = limit.resetsAt, resets > Date() {
            let formatted = DateFormatter.localizedString(from: resets, dateStyle: .none, timeStyle: .short)
            return notice.show("Usage limit reached · resets at \(formatted)", actionTitle: "Auto-Resume", actionEnabled: enabled, isWarning: true)
        }
        return notice.show(nil)
    }

    private func animatePanels() {
        UIView.animate(withDuration: 0.25) {
            self.view.layoutIfNeeded()
        }
    }

    private func configurePanels() {
        question.onAnswer = { [weak self] item, answers, cancelled in
            self?.controller.answer(item, answers: answers, cancelled: cancelled)
        }
        question.onChange = { [weak self] item, answers in
            self?.controller.questionAnswersChanged(answers, for: item)
        }
        questionPrompt.onOpen = { [weak self] in self?.openQuestionSheet() }
        approval.onAnswer = { [weak self] item, allow, always in
            self?.controller.approve(item, allow: allow, always: always)
        }
        queue.onEdit = { [weak self] prompt in self?.editQueued(prompt) }
        queue.onRemove = { [weak self] prompt in self?.controller.removeQueued(prompt) }
        queue.onDeliver = { [weak self] prompt in self?.deliverQueued(prompt) }
        queue.onMoveEarlier = { [weak self] prompt in self?.controller.moveQueuedEarlier(prompt) }
        queue.onResume = { [weak self] in self?.controller.resumeQueue() }
        notice.onAction = { [weak self] in self?.controller.toggleResumeAtReset() }
        activity.onRevealTasks = { [weak self] in
            guard let self, let id = taskProgress.target else { return }
            reveal(id)
        }
        activity.onShowAgent = { [weak self] agent in self?.showSteps(agent) }
        activity.onStopAgent = { [weak self] agent in self?.stopTask(agent) }
        suggestions.onChoose = { [weak self] suggestion in self?.choose(suggestion) }
    }

    // MARK: Questions

    private func openQuestionSheet() {
        guard presentedViewController == nil, let pending = controller.pendingQuestion else { return }
        let sheet = AgentQuestionSheetController()
        sheet.form.onAnswer = { [weak self] item, answers, cancelled in
            self?.controller.answer(item, answers: answers, cancelled: cancelled)
        }
        sheet.form.onChange = { [weak self] item, answers in
            self?.controller.questionAnswersChanged(answers, for: item)
        }
        _ = sheet.form.update(pending, enabled: !controller.busy, saved: controller.draft.answers[pending.id])
        questionSheet = sheet
        present(sheet.inSheet(), animated: true)
    }

    /// Keeps the open form's sheet in step, and closes it once the question is answered.
    private func updateQuestionSheet(_ item: AgentChatItem?, enabled: Bool, saved: [String: [String]]?) {
        guard let sheet = questionSheet else { return }
        guard let item else {
            questionSheet = nil
            sheet.dismiss(animated: true)
            return
        }
        _ = sheet.form.update(item, enabled: enabled, saved: saved)
    }

    // MARK: Suggestions

    /// Offers commands after `/` and files or conversations after `@`, for the token the caret is in.
    private func composerEditing(_ text: String, selection: NSRange) {
        let trigger = AgentComposerTrigger.parse(text: text, selection: selection)
        guard trigger != suggestionTrigger else { return }
        suggestionTrigger = trigger
        suggestionTask?.cancel()
        guard let trigger else {
            if suggestions.show(nil) { animatePanels() }
            return
        }
        suggestionTask = Task { [weak self] in
            guard let self else { return }
            let (found, message) = await suggestions(for: trigger)
            guard !Task.isCancelled, suggestionTrigger == trigger else { return }
            if suggestions.show(found, message: message) { animatePanels() }
        }
    }

    private func suggestions(for trigger: AgentComposerTrigger) async -> ([AgentComposerSuggestion], String?) {
        switch trigger.kind {
        case .command:
            let snapshot = controller.snapshot
            let context = try? await controller.composerContext()
            let found = AgentComposerSuggestions.commands(trigger.query,
                                                          descriptors: (snapshot?.commandDescriptors ?? []) + (context?.commands ?? []),
                                                          names: snapshot?.commands ?? [], skills: context?.skills ?? [])
            return (found, found.isEmpty ? "No commands match “/\(trigger.query)”" : nil)
        case .mention:
            // Conversations of the project come first; a repository's own work has files only.
            let threads = controller.inProject
                ? AgentComposerSuggestions.threads(trigger.query, threads: controller.mentionThreads) : []
            do {
                let files = AgentComposerSuggestions.files(trigger.query, paths: try await controller.repositoryFiles())
                let found = Array((threads + files).prefix(AgentComposerSuggestions.limit))
                return (found, found.isEmpty ? "Nothing matches “@\(trigger.query)”" : nil)
            } catch {
                return (threads, threads.isEmpty ? "Couldn't list the files: \(error.localizedDescription)" : nil)
            }
        }
    }

    private func choose(_ suggestion: AgentComposerSuggestion) {
        guard let trigger = suggestionTrigger else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        composer.replace(trigger.range, with: suggestion.insertion)
    }

    // MARK: Queue

    /// Edits a queued prompt's text in a sheet that streaming updates leave
    /// alone; its files stay with it, and saving doesn't send it.
    private func editQueued(_ prompt: AgentQueuedPrompt) {
        guard presentedViewController == nil else { return }
        let editor = TextEditorViewController(
            title: "Edit Queued Prompt",
            note: prompt.state == .uncertain
                ? "The earlier delivery may have reached the agent. Editing doesn't send it again. Its attachments stay with it."
                : "Its attachments stay with it. Saving doesn't send it.",
            text: prompt.text, option: "Use the current model, reasoning effort and plan mode") { [weak self] outcome in
                guard case .saved(let text, let useCurrentSettings) = outcome else { return }
                self?.controller.editQueued(prompt, text: text, useCurrentSettings: useCurrentSettings)
            }
        present(editor.inSheet(), animated: true)
    }

    /// Sends a queued prompt now; one that may already have reached the agent asks first.
    private func deliverQueued(_ prompt: AgentQueuedPrompt) {
        guard prompt.state == .uncertain || prompt.state == .failed else {
            controller.deliverQueued(prompt)
            return
        }
        let alert = UIAlertController(
            title: "Send This Prompt Again?",
            message: "The earlier delivery may have reached the agent. Review the conversation first; sending again can repeat its actions.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Send Again", style: .default) { [weak self] _ in
            self?.controller.deliverQueued(prompt)
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    /// A new conversation: which agent it starts with, where, and that the button below changes it.
    private func showEmpty(_ provider: AgentProviderConfig) {
        var empty = UIContentUnavailableConfiguration.empty()
        empty.image = AgentLogo.image(provider, side: 44)
        empty.imageProperties.maximumSize = CGSize(width: 44, height: 44)
        empty.text = "New Agent"
        let place = controller.inProject ? "this project" : "this repository"
        empty.secondaryText = "\(provider.title) runs on your Mac, in \(place). Tap the model below the message to choose another agent or model."
        emptyView.configuration = empty
    }

    // MARK: Navigation

    /// The pane's own commands, for the tab's menu: finding text and prompts, forking,
    /// continuing and clearing conversations, and the provider's own permission mode. A
    /// new conversation leaves out what needs messages.
    func paneMenu(openBeside: @escaping (AgentChatSnapshot) -> Void) -> UIMenu {
        menuOpenBeside = openBeside
        let hasPrompts = controller.items.contains { $0.kind == .user }
        let started = !controller.isEmptyConversation
        let find = UIAction(title: "Find…", image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
            self?.showFind()
        }
        let outline = UIAction(title: "Prompts…", image: UIImage(systemName: "list.bullet.indent")) { [weak self] _ in
            self?.showOutline()
        }
        let fork = UIAction(title: "Fork Conversation", image: UIImage(systemName: "arrow.triangle.branch")) { [weak self] _ in
            self?.fork(at: nil)
        }
        let clear = UIAction(title: "Clear Conversation…", image: UIImage(systemName: "eraser"),
                             attributes: controller.isBusy ? .disabled : []) { [weak self] _ in self?.confirmClear() }
        let history = UIAction(title: "History…", image: UIImage(systemName: "clock.arrow.circlepath"),
                               attributes: loadingHistory ? .disabled : []) { [weak self] _ in
            self?.showSavedConversations(openBeside: openBeside)
        }
        let changes = [permissionMenu(), hasPrompts ? fork : nil, started ? clear : nil].compactMap { $0 as UIMenuElement? }
        return UIMenu(options: .displayInline, children: [
            UIMenu(options: .displayInline, children: (started ? [find] : []) + (hasPrompts ? [outline] : []) + [history]),
            UIMenu(options: .displayInline, children: changes),
        ])
    }

    /// What the conversation may do without asking: Ask, Accept edits, Auto, Full access.
    private func permissionMenu() -> UIMenu? {
        let levels = controller.permissionLevels
        guard !levels.isEmpty, let provider = controller.snapshot?.provider else { return nil }
        let current = controller.permissionLevel
        let actions = levels.map { level in
            let action = UIAction(title: level.title, state: current == level ? .on : .off) { [weak self] _ in
                self?.setPermissionLevel(level)
            }
            action.subtitle = level.summary(for: provider)
            return action
        }
        let menu = UIMenu(title: "Permissions", image: UIImage(systemName: "checkmark.shield"), children: actions)
        menu.subtitle = current.title
        return menu
    }

    private func setPermissionLevel(_ level: AgentPermissionLevel) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await controller.setPermissionLevel(level)
            } catch {
                showProblem("Couldn't change permissions: \(error.localizedDescription)")
            }
        }
    }

    /// A searchable list of the conversation's prompts; choosing one shows it.
    func showOutline() {
        guard presentedViewController == nil else { return }
        let picker = SearchPickerViewController(title: "Prompts", placeholder: "Search prompts") { [weak self] entry in
            self?.revealPrompt(entry.id)
        }
        let items = controller.transcript?.items ?? controller.items
        picker.update(AgentPromptNavigation.entries(items), note: "The prompts this conversation still holds.")
        present(picker.inSheet(), animated: true)
    }

    /// Find in Conversation, which can search the messages a long conversation no longer holds.
    func showFind() {
        guard presentedViewController == nil, !controller.isEmptyConversation else { return }
        let find = AgentFindController(controller: controller) { [weak self] id in self?.revealAnywhere(id) }
        present(find.inSheet(), animated: true)
    }

    /// Shows the prompt before or after the last one moved to, or else the
    /// one above or below the top of the screen.
    private func navigatePrompt(previous: Bool) {
        let prompts = order.filter { if case .user? = rows[$0] { true } else { false } }
        let id: String?
        if let current = navigationPromptID {
            id = AgentPromptNavigation.destination(ids: prompts, current: current, previous: previous)
        } else {
            let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
            let positions = prompts.compactMap { id -> (String, CGFloat)? in
                guard let path = dataSource.indexPath(for: id),
                      let frame = collectionView.layoutAttributesForItem(at: path)?.frame else { return nil }
                return (id, frame.minY)
            }
            id = previous ? positions.last(where: { $0.1 < top - 1 })?.0 : positions.first(where: { $0.1 > top + 1 })?.0
        }
        guard let id else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        revealPrompt(id)
    }

    private func revealPrompt(_ id: String) {
        reveal(id)
        navigationPromptID = id
    }

    /// Scrolls `id` to the top, unfolding its turn and group when one of its steps.
    private func reveal(_ id: String) {
        if rows[id] == nil {
            expandedFolds.formUnion(AgentTranscript.folds(holding: id, in: controller.transcript ?? controller.snapshot))
            apply(currentRows())
        }
        guard let path = dataSource.indexPath(for: id) else { return }
        followsEnd = false
        collectionView.scrollToItem(at: path, at: .top, animated: true)
        UISelectionFeedbackGenerator().selectionChanged()
        if let cell = collectionView.cellForItem(at: path) { UIAccessibility.post(notification: .layoutChanged, argument: cell) }
    }

    /// Reveals `id`, loading earlier messages first when it's among those not shown yet.
    private func revealAnywhere(_ id: String) {
        if rows[id] != nil || (controller.transcript ?? controller.snapshot)?.items.contains(where: { $0.id == id }) == true {
            reveal(id)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            guard await controller.loadEarlier(until: id) else {
                showProblem("That message is no longer in the conversation.")
                return
            }
            apply(currentRows())
            reveal(id)
        }
    }

    /// Opens a conversation a reply links to.
    func openThread(_ link: AgentThreadLink) {
        guard link.session != controller.session else { return }
        guard let onOpenThread else {
            showProblem("Open that conversation from its repository's tabs.")
            return
        }
        onOpenThread(link.repository ?? controller.repository, link.session)
    }

    private func openBeside(_ snapshot: AgentChatSnapshot) {
        guard let open = onOpenBeside ?? menuOpenBeside else {
            showProblem("The fork is ready in the Mac's history.", info: true)
            return
        }
        open(snapshot)
    }

    /// The files a turn changed, with their diffs to read and comment on.
    private func showChanges(_ checkpoint: AgentTurnCheckpoint) {
        guard presentedViewController == nil else { return }
        let changes = AgentChangesViewController(controller: controller, checkpoint: checkpoint)
        changes.onCommentsChanged = { [weak self] in self?.reconfigureChanges() }
        changes.onAddedToMessage = { [weak self] in
            guard let self else { return }
            composer.update(controller)
            composer.focus()
        }
        present(changes.inSheet(), animated: true)
    }

    /// Redraws the changed-files rows, whose comment counts may have changed.
    private func reconfigureChanges() {
        reconfigure(order.filter { if case .changes? = rows[$0] { true } else { false } })
    }

    private func reconfigure(_ ids: [String]) {
        var snapshot = dataSource.snapshot()
        let present = ids.filter { snapshot.indexOfItem($0) != nil }
        guard !present.isEmpty else { return }
        snapshot.reconfigureItems(present)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// Lists the conversations Claude Code and Codex saved for this folder;
    /// choosing one continues it here when nothing has been said yet, or
    /// beside this pane otherwise.
    private func showSavedConversations(openBeside: @escaping (AgentChatSnapshot) -> Void) {
        guard !loadingHistory, presentedViewController == nil else { return }
        loadingHistory = true
        Task { [weak self] in
            guard let self else { return }
            defer { loadingHistory = false }
            let reply: AgentHistoryReply
            do {
                reply = try await controller.savedConversations()
            } catch {
                showHistoryProblem(error, doing: "list saved conversations")
                return
            }
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .short
            let picker = SearchPickerViewController(title: "Continue a Conversation", placeholder: "Search titles or agents") {
                [weak self] entry in
                guard let saved = reply.entries.first(where: { $0.id == entry.id }) else { return }
                self?.continueConversation(saved, openBeside: openBeside)
            }
            picker.update(reply.entries.map { entry in
                AgentPickerEntry(id: entry.id, title: entry.title,
                                 detail: entry.provider.name + " · " + formatter.localizedString(for: entry.updatedAt, relativeTo: Date()))
            }, note: reply.truncated ? "The newest \(AgentHistoryReply.maxEntries) conversations. The Mac left older ones out."
                : reply.entries.isEmpty ? "Claude Code and Codex saved no other conversations for this folder."
                : "Conversations saved for this folder on the Mac.")
            present(picker.inSheet(), animated: true)
        }
    }

    private func continueConversation(_ entry: AgentHistoryEntry, openBeside: @escaping (AgentChatSnapshot) -> Void) {
        guard !loadingHistory else { return }
        loadingHistory = true
        Task { [weak self] in
            guard let self else { return }
            defer { loadingHistory = false }
            do {
                if let other = try await controller.continueConversation(entry) { openBeside(other) }
            } catch {
                showHistoryProblem(error, doing: "continue that conversation")
            }
        }
    }

    private func showHistoryProblem(_ error: Error, doing action: String) {
        showProblem("Couldn't \(action): \(error.localizedDescription)")
    }

    // MARK: Branch and undo

    /// A new conversation beside this one: everything said so far, or with `item`, what
    /// came before that message.
    private func fork(at item: String?) {
        Task { [weak self] in
            guard let self else { return }
            do {
                openBeside(try await controller.fork(at: item))
            } catch {
                showProblem("Couldn't fork the conversation: \(error.localizedDescription)")
            }
        }
    }

    /// Edit from Here: the conversation goes back to before `item`, which returns to the
    /// composer, optionally with the files as they were.
    private func editFromHere(_ item: AgentChatItem) {
        guard let snapshot = controller.snapshot else { return }
        if let reason = AgentRewindAvailability.reason(snapshot, item: item) {
            showAlert("Can't Edit from Here", message: reason)
            return
        }
        let removed = AgentRewindAvailability.removedTurns(snapshot, item: item)
        let later = removed.count - 1
        var message = "This message returns to the composer to edit and send again."
        if later > 0 { message += later == 1 ? " The reply after it leaves the conversation." : " The \(later + 1) turns from it leave the conversation." }
        let alert = UIAlertController(title: "Edit from Here?", message: message, preferredStyle: .alert)
        if AgentRewindAvailability.canRestoreFiles(removed) {
            alert.addAction(UIAlertAction(title: "Edit and Restore Files", style: .destructive) { [weak self] _ in
                self?.rewind(item, restoreFiles: true, force: false)
            })
            alert.addAction(UIAlertAction(title: "Edit and Keep Files", style: .default) { [weak self] _ in
                self?.rewind(item, restoreFiles: false, force: false)
            })
        } else {
            alert.addAction(UIAlertAction(title: "Edit", style: .default) { [weak self] _ in
                self?.rewind(item, restoreFiles: false, force: false)
            })
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    private func rewind(_ item: AgentChatItem, restoreFiles: Bool, force: Bool) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await controller.rewind(to: item, restoreFiles: restoreFiles, force: force)
                composer.update(controller)
                composer.focus()
            } catch let conflict as AgentFileConflict {
                confirmOverwrite(conflict, action: "Restore Anyway") { [weak self] in
                    self?.rewind(item, restoreFiles: restoreFiles, force: true)
                }
            } catch {
                showProblem("Couldn't go back: \(error.localizedDescription)")
            }
        }
    }

    /// Puts the files a turn changed back as they were before it.
    private func revert(_ checkpoint: AgentTurnCheckpoint) {
        if let blocked = AgentRewindAvailability.revertBlocked(controller.snapshot) {
            showAlert("Can't Revert Now", message: blocked)
            return
        }
        let files = checkpoint.totalFiles == 1 ? "The file this turn changed goes" : "The \(checkpoint.totalFiles) files this turn changed go"
        let alert = UIAlertController(title: "Revert These Changes?", message: "\(files) back to how they were before it.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Revert", style: .destructive) { [weak self] _ in self?.performRevert(checkpoint, force: false) })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    private func performRevert(_ checkpoint: AgentTurnCheckpoint, force: Bool) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let reply = try await controller.revert(checkpoint, force: force)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showProblem(AgentRewindAvailability.outcome(reply), info: true)
            } catch let conflict as AgentFileConflict {
                confirmOverwrite(conflict, action: "Revert Anyway") { [weak self] in self?.performRevert(checkpoint, force: true) }
            } catch {
                showProblem("Couldn't revert: \(error.localizedDescription)")
            }
        }
    }

    private func retryCheckpoint(turn: String) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await controller.retryCheckpoint(turn: turn)
            } catch {
                showProblem("Couldn't record the changes: \(error.localizedDescription)")
            }
        }
    }

    /// Files changed since the turn: going on overwrites those changes.
    private func confirmOverwrite(_ conflict: AgentFileConflict, action: String, perform: @escaping () -> Void) {
        let names = conflict.paths.prefix(5).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        let more = conflict.paths.count > 5 ? " and \(conflict.paths.count - 5) more" : ""
        let alert = UIAlertController(title: "Files Changed Since",
                                      message: "\(names)\(more) changed after this turn. Going on overwrites those changes.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: action, style: .destructive) { _ in perform() })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    private func confirmClear() {
        let alert = UIAlertController(title: "Clear Conversation?",
                                      message: "This pane starts a new conversation. The one so far stays in the Mac's history.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Clear", style: .destructive) { [weak self] _ in
            guard let self else { return }
            Task {
                do {
                    try await self.controller.clear()
                    self.expandedFolds = []
                    self.expandedItems = []
                } catch {
                    self.showProblem("Couldn't clear the conversation: \(error.localizedDescription)")
                }
            }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    private func showAlert(_ title: String, message: String) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    // MARK: More

    /// The steps of an agent this conversation's agent started.
    private func showSteps(_ agent: AgentSubagent) {
        guard presentedViewController == nil else { return }
        present(AgentSubagentStepsController(controller: controller, subagent: agent).inSheet(), animated: true)
    }

    private func stopTask(_ agent: AgentSubagent) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await controller.stopTask(agent.id)
            } catch {
                showProblem("Couldn't stop \(agent.description): \(error.localizedDescription)")
            }
        }
    }

    /// A tool's whole output, which the transcript keeps only part of.
    private func showOutput(_ item: AgentChatItem) {
        guard presentedViewController == nil else { return }
        let viewer = AgentTextViewerController(title: ToolStep(item).verb, monospaced: true) { [controller] in
            let output = try await controller.toolOutput(item.id)
            return output.truncated ? output.text + "\n\n[The rest of the output wasn't kept.]" : output.text
        }
        present(viewer.inSheet(), animated: true)
    }

    // MARK: Text size

    /// Markdown is drawn for a text size: forget what was drawn and draw the rows again.
    private func textSizeChanged() {
        MarkdownTextBlockView.clearCache()
        reconfigure(order)
        collectionView.collectionViewLayout.invalidateLayout()
    }

    // MARK: Transcript

    private func configureDataSource() {
        let user = UICollectionView.CellRegistration<UserMessageCell, String> { [weak self] cell, _, id in
            guard let self, case .user(let item)? = rows[id] else { return }
            cell.onToggle = { [weak self] in self?.toggleItem(id) }
            cell.configure(item, expanded: expandedItems.contains(id)) { [weak self] attachment in self?.image(attachment, in: item) }
        }
        let assistant = UICollectionView.CellRegistration<AssistantMessageCell, String> { [weak self] cell, _, id in
            guard let self, case .assistant(let item)? = rows[id] else { return }
            cell.onResize = { [weak self] in self?.resizeRows() }
            cell.configure(item.text)
        }
        let plan = UICollectionView.CellRegistration<PlanCell, String> { [weak self] cell, _, id in
            guard let self, case .plan(let item)? = rows[id] else { return }
            cell.onResize = { [weak self] in self?.resizeRows() }
            cell.configure(item)
        }
        let todo = UICollectionView.CellRegistration<TodoCell, String> { [weak self] cell, _, id in
            guard case .todo(_, let list)? = self?.rows[id] else { return }
            cell.configure(list)
        }
        let tool = UICollectionView.CellRegistration<ToolCell, String> { [weak self] cell, _, id in
            guard let self, case .tool(let item)? = rows[id] else { return }
            cell.configure(item, expanded: expandedItems.contains(id), nested: nestedSteps.contains(id))
        }
        let thinking = UICollectionView.CellRegistration<ThinkingCell, String> { [weak self] cell, _, id in
            guard let self, case .thinking(let item)? = rows[id] else { return }
            cell.onResize = { [weak self] in self?.resizeRows() }
            cell.configure(item, expanded: expandedItems.contains(id), nested: nestedSteps.contains(id))
        }
        let earlier = UICollectionView.CellRegistration<EarlierCell, String> { [weak self] cell, _, id in
            guard let self, case .earlier(let hidden)? = rows[id] else { return }
            cell.configure(hidden: hidden, loading: controller.loadingEarlier)
        }
        let notice = UICollectionView.CellRegistration<NoticeCell, String> { [weak self] cell, _, id in
            guard case .notice(let item, let isError)? = self?.rows[id] else { return }
            cell.configure(item, isError: isError)
        }
        let automatic = UICollectionView.CellRegistration<AutomaticTurnCell, String> { [weak self] cell, _, id in
            guard let self, case .automaticTurn(_, let note)? = rows[id] else { return }
            cell.onResize = { [weak self] in self?.resizeRows() }
            cell.configure(note, expanded: expandedItems.contains(id))
        }
        let work = UICollectionView.CellRegistration<WorkCell, String> { [weak self] cell, _, id in
            guard case .work(_, let duration, let expanded)? = self?.rows[id] else { return }
            cell.configure(duration: duration, expanded: expanded)
        }
        let steps = UICollectionView.CellRegistration<StepGroupCell, String> { [weak self] cell, _, id in
            guard case .steps(let group)? = self?.rows[id] else { return }
            cell.configure(group)
        }
        let working = UICollectionView.CellRegistration<WorkingCell, String> { [weak self] cell, _, id in
            guard case .working(let turn)? = self?.rows[id] else { return }
            cell.configure(turn: turn)
        }
        let changes = UICollectionView.CellRegistration<ChangesCell, String> { [weak self] cell, _, id in
            guard let self, case .changes(_, let checkpoint)? = rows[id] else { return }
            cell.configure(checkpoint, comments: controller.reviewComments(for: checkpoint.id).count)
        }
        let turnEnd = UICollectionView.CellRegistration<TurnEndCell, String> { [weak self] cell, _, id in
            guard case .turnEnd(_, let completedAt, let reply)? = self?.rows[id] else { return }
            cell.configure(completedAt: completedAt)
            cell.onCopy = {
                UIPasteboard.general.string = reply
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { [weak self] view, path, id in
            switch self?.rows[id] {
            case .user?: view.dequeueConfiguredReusableCell(using: user, for: path, item: id)
            case .assistant?: view.dequeueConfiguredReusableCell(using: assistant, for: path, item: id)
            case .tool?: view.dequeueConfiguredReusableCell(using: tool, for: path, item: id)
            case .thinking?: view.dequeueConfiguredReusableCell(using: thinking, for: path, item: id)
            case .earlier?: view.dequeueConfiguredReusableCell(using: earlier, for: path, item: id)
            case .work?: view.dequeueConfiguredReusableCell(using: work, for: path, item: id)
            case .steps?: view.dequeueConfiguredReusableCell(using: steps, for: path, item: id)
            case .working?: view.dequeueConfiguredReusableCell(using: working, for: path, item: id)
            case .changes?: view.dequeueConfiguredReusableCell(using: changes, for: path, item: id)
            case .plan?: view.dequeueConfiguredReusableCell(using: plan, for: path, item: id)
            case .todo?: view.dequeueConfiguredReusableCell(using: todo, for: path, item: id)
            case .automaticTurn?: view.dequeueConfiguredReusableCell(using: automatic, for: path, item: id)
            case .turnEnd?: view.dequeueConfiguredReusableCell(using: turnEnd, for: path, item: id)
            case .notice?, nil: view.dequeueConfiguredReusableCell(using: notice, for: path, item: id)
            }
        }
    }

    /// A sent image, or nil while it loads; the row redraws once it has.
    private func image(_ attachment: AgentChatAttachmentDescriptor, in item: AgentChatItem) -> UIImage? {
        if let cached = images.object(forKey: attachment.id as NSString) { return cached }
        guard loadingImages.insert(attachment.id).inserted else { return nil }
        Task { [weak self] in
            guard let self else { return }
            let data = try? await controller.attachment(item: item.id, id: attachment.id).data
            let image = await Task.detached {
                data.flatMap { SafeImage.thumbnail($0, maxPixelSize: SafeImage.previewPixelSize) }.map { UIImage(cgImage: $0) }
            }.value
            loadingImages.remove(attachment.id)
            guard let image else { return }
            images.setObject(image, forKey: attachment.id as NSString)
            var snapshot = dataSource.snapshot()
            guard snapshot.indexOfItem(item.id) != nil else { return }
            snapshot.reconfigureItems([item.id])
            await dataSource.apply(snapshot, animatingDifferences: false)
        }
        return nil
    }

    /// A fold inside a message opened or closed: the rows take their new heights.
    private func resizeRows() {
        UIView.animate(withDuration: 0.25) {
            self.collectionView.collectionViewLayout.invalidateLayout()
            self.collectionView.layoutIfNeeded()
        }
    }

    /// Applies new rows, reconfiguring only the ones whose content changed. Earlier
    /// messages loading above keep the row the reader was on where it was.
    private func apply(_ next: [TranscriptRow], keepsPlace: Bool = false) {
        let wasAtBottom = !keepsPlace && (isNearBottom || !didInitialScroll)
        let previous = rows
        var nextRows: [String: TranscriptRow] = [:]
        var nextOrder: [String] = []
        for row in next where nextRows[row.id] == nil {
            nextRows[row.id] = row
            nextOrder.append(row.id)
        }
        rows = nextRows
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(nextOrder)
        let previousNested = nestedSteps
        nestedSteps = Set(nextRows.values.flatMap { row -> [String] in
            if case .steps(let group) = row, group.expanded { group.steps } else { [] }
        })
        // A step that joined an open group moves in under it.
        let changed = nextOrder.filter { id in
            guard let old = previous[id] else { return false }
            return old != nextRows[id] || previousNested.contains(id) != nestedSteps.contains(id)
        }
        // Reconfiguring keeps the cell, so only rows that keep their kind may.
        let sameKind = changed.filter { previous[$0]?.kind == nextRows[$0]?.kind }
        snapshot.reconfigureItems(sameKind)
        snapshot.reloadItems(changed.filter { !sameKind.contains($0) })
        let structural = nextOrder != order
        // New rows at the end while the reader is up the conversation.
        if structural, didInitialScroll, !wasAtBottom, !keepsPlace, nextOrder.last != order.last { unseenBelow = true }
        order = nextOrder
        let anchor = structural ? earlierAnchor : nil
        if anchor != nil { earlierAnchor = nil }
        dataSource.apply(snapshot, animatingDifferences: didInitialScroll && structural && anchor == nil) { [weak self] in
            guard let self else { return }
            if let anchor {
                keep(anchor)
                return
            }
            guard wasAtBottom, !nextOrder.isEmpty else { return }
            if didInitialScroll {
                scrollToBottom(animated: true)
                return
            }
            scrollToBottom(animated: false)
            didInitialScroll = true
        }
    }

    /// Scrolls so the anchor row sits where it was before rows went in above it.
    private func keep(_ anchor: (id: String, offset: CGFloat)) {
        collectionView.layoutIfNeeded()
        guard let path = dataSource.indexPath(for: anchor.id),
              let frame = collectionView.layoutAttributesForItem(at: path)?.frame else { return }
        collectionView.contentOffset.y = frame.minY - anchor.offset
    }

    /// Reads the page of earlier messages, keeping the first row on screen in place.
    private func loadEarlier() {
        guard !controller.loadingEarlier else { return }
        followsEnd = false
        let top = collectionView.contentOffset.y
        let visible = collectionView.indexPathsForVisibleItems.sorted()
        for path in visible {
            guard let id = dataSource.itemIdentifier(for: path), id != "earlier",
                  let frame = collectionView.layoutAttributesForItem(at: path)?.frame else { continue }
            earlierAnchor = (id, frame.minY - top)
            break
        }
        controller.loadEarlier()
    }

    private var isNearBottom: Bool {
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        return collectionView.contentSize.height - visibleBottom < 120
    }

    private func scrollToBottom(animated: Bool) {
        let height = collectionView.contentSize.height + collectionView.adjustedContentInset.bottom
        let offset = max(-collectionView.adjustedContentInset.top, height - collectionView.bounds.height)
        collectionView.setContentOffset(CGPoint(x: 0, y: offset), animated: animated)
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return false }
        switch rows[id] {
        case .tool?, .thinking?, .automaticTurn?:
            toggleItem(id)
        case .work(let turn, _, _)?:
            toggleFold(turn)
        case .steps(let group)?:
            toggleFold(group.id)
        case .changes(_, let checkpoint)?:
            showChanges(checkpoint)
        case .earlier?:
            loadEarlier()
        default:
            break
        }
        UISelectionFeedbackGenerator().selectionChanged()
        return false
    }

    private func toggleItem(_ id: String) {
        expandedItems.formSymmetricDifference([id])
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems([id])
        dataSource.apply(snapshot, animatingDifferences: true)
    }

    /// Opens or closes a turn's work or a group of steps, which grows down from its line.
    private func toggleFold(_ id: String) {
        followsEnd = false
        expandedFolds.formSymmetricDifference([id])
        apply(currentRows(), keepsPlace: true)
    }

    /// Long press offers a row's actions: copying, and for a sent message forking and
    /// editing from there, for changes reverting them, for a step its whole output. On a
    /// reply's text it selects instead, so part of the reply can be copied.
    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let path = indexPaths.first, let id = dataSource.itemIdentifier(for: path), let row = rows[id] else { return nil }
        if case .user = row {} else if isOnMessageText(point, in: collectionView) { return nil }
        let actions = menuActions(row)
        guard !actions.isEmpty else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in UIMenu(children: actions) })
    }

    private func menuActions(_ row: TranscriptRow) -> [UIMenuElement] {
        var actions: [UIMenuElement] = []
        if let text = copyText(row) {
            actions.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = text
            })
        }
        switch row {
        case .user(let item):
            let canFork = controller.provider == .claude
            var branch: [UIMenuElement] = [
                UIAction(title: "Edit from Here…", image: UIImage(systemName: "pencil")) { [weak self] _ in self?.editFromHere(item) },
            ]
            if canFork {
                let fork = UIAction(title: "Fork from Here", image: UIImage(systemName: "arrow.triangle.branch")) { [weak self] _ in
                    self?.fork(at: item.id)
                }
                fork.subtitle = "A new conversation with what came before this message"
                branch.append(fork)
            }
            branch.append(UIAction(title: "Fork Conversation", image: UIImage(systemName: "arrow.triangle.branch")) { [weak self] _ in
                self?.fork(at: nil)
            })
            if let turn = (controller.snapshot?.turns ?? []).first(where: { $0.userItemID == item.id }),
               turn.checkpointStatus?.state == .unavailable, turn.checkpointStatus?.retryable == true {
                branch.append(UIAction(title: "Record Changes Again", image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                    self?.retryCheckpoint(turn: turn.userItemID)
                })
            }
            actions.append(UIMenu(options: .displayInline, children: branch))
        case .assistant(let item):
            actions.append(UIAction(title: "Select Text", image: UIImage(systemName: "selection.pin.in.out")) { [weak self] _ in
                guard let self, presentedViewController == nil else { return }
                present(AgentTextViewerController(title: "Reply", text: item.text).inSheet(), animated: true)
            })
            actions.append(UIAction(title: "Fork Conversation", image: UIImage(systemName: "arrow.triangle.branch")) { [weak self] _ in
                self?.fork(at: nil)
            })
        case .tool(let item):
            actions.append(UIAction(title: "Show Full Output", image: UIImage(systemName: "text.alignleft")) { [weak self] _ in
                self?.showOutput(item)
            })
            if let agent = controller.snapshot?.subagents?.first(where: { $0.toolUseID == item.id }) {
                actions.append(UIAction(title: "Show Agent Steps", image: UIImage(systemName: "list.bullet.rectangle")) {
                    [weak self] _ in self?.showSteps(agent)
                })
            }
        case .changes(_, let checkpoint):
            actions.append(UIAction(title: "Show Changes", image: UIImage(systemName: "plus.forwardslash.minus")) { [weak self] _ in
                self?.showChanges(checkpoint)
            })
            actions.append(UIAction(title: "Revert Changes…", image: UIImage(systemName: "arrow.uturn.backward"),
                                    attributes: .destructive) { [weak self] _ in self?.revert(checkpoint) })
        default:
            break
        }
        return actions
    }

    private func isOnMessageText(_ point: CGPoint, in collectionView: UICollectionView) -> Bool {
        var view = collectionView.hitTest(point, with: nil)
        while let current = view, current !== collectionView {
            if current is TranscriptTextView { return true }
            view = current.superview
        }
        return false
    }

    private func copyText(_ row: TranscriptRow?) -> String? {
        let text: String?
        switch row {
        case .user(let item)?, .assistant(let item)?: text = item.text
        case .plan(let item)?: text = item.detail ?? item.text
        case .todo(_, let list)?:
            text = list.steps.map { ($0.status == .completed ? "- [x] " : "- [ ] ") + $0.text }.joined(separator: "\n")
        case .tool(let item)?: text = item.tool?.output ?? item.detail ?? item.tool?.summary
        case .thinking(let item)?: text = item.detail
        case .automaticTurn(_, let note)?: text = [note.title, note.body].compactMap { $0 }.joined(separator: "\n\n")
        case .turnEnd(_, _, let reply)?: text = reply
        default: text = nil
        }
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

// MARK: Attachments

extension AgentPaneViewController: PHPickerViewControllerDelegate, UIDocumentPickerDelegate,
    UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    func pickAttachments(from source: AttachmentSource) {
        let room = AgentChatAttachment.maxCount - controller.draft.attachments.count
        guard room > 0 else {
            showAttachmentProblem("A message can carry up to \(AgentChatAttachment.maxCount) files.")
            return
        }
        switch source {
        case .photos:
            var configuration = PHPickerConfiguration()
            configuration.filter = .images
            configuration.selectionLimit = room
            let picker = PHPickerViewController(configuration: configuration)
            picker.delegate = self
            present(picker, animated: true)
        case .camera:
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.delegate = self
            present(picker, animated: true)
        case .files:
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
            picker.allowsMultipleSelection = true
            picker.delegate = self
            present(picker, animated: true)
        }
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        for result in results {
            let name = (result.itemProvider.suggestedName ?? "Photo") + ".jpg"
            result.itemProvider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, _ in
                let attachment = data.flatMap { AttachmentFiles.photo($0, name: name) }
                Task { @MainActor in
                    guard let attachment else {
                        self?.showAttachmentProblem("Couldn't read \(name).")
                        return
                    }
                    self?.addAttachment(attachment)
                }
            }
        }
    }

    func imagePickerController(_ picker: UIImagePickerController,
                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        guard let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 1),
              let attachment = AttachmentFiles.photo(data, name: "Photo.jpg") else { return }
        addAttachment(attachment)
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        for url in urls {
            guard let attachment = AttachmentFiles.file(at: url) else {
                showAttachmentProblem("Couldn't read \(url.lastPathComponent).")
                continue
            }
            addAttachment(attachment)
        }
    }

    /// Images pasted into the message attach to it, as photos do.
    func attachPasted(_ images: [UIImage]) {
        for (index, image) in images.enumerated() {
            guard let data = image.jpegData(compressionQuality: 1),
                  let attachment = AttachmentFiles.photo(data, name: images.count == 1 ? "Pasted Image.jpg" : "Pasted Image \(index + 1).jpg")
            else {
                showAttachmentProblem("Couldn't read the pasted image.")
                continue
            }
            addAttachment(attachment)
        }
    }

    private func addAttachment(_ attachment: AgentChatAttachment) {
        if let problem = controller.attach(attachment) {
            showAttachmentProblem(problem)
            return
        }
        composer.update(controller)
    }

    private func showAttachmentProblem(_ message: String) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: "Can't Attach", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

/// Turns picked photos and files into attachments the agent can read.
enum AttachmentFiles {
    /// Photos are sent as JPEG no larger than an agent reads, whatever their format.
    static func photo(_ data: Data, name: String) -> AgentChatAttachment? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.85) else { return nil }
        return AgentChatAttachment(name: name, mimeType: "image/jpeg", data: jpeg)
    }

    static func file(at url: URL) -> AgentChatAttachment? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let name = url.lastPathComponent
        let mimeType = AgentDraftAttachments.mimeType(forFilename: name)
        if AgentDraftAttachments.needsConversion(mimeType: mimeType) {
            return photo(data, name: url.deletingPathExtension().lastPathComponent + ".jpg")
        }
        return AgentChatAttachment(name: name, mimeType: mimeType, data: data)
    }
}
