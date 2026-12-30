import TabCommon
import TabMobileKit
import TabProtocol
import UIKit
import UniformTypeIdentifiers

/// The message field: Return sends from a hardware keyboard, Shift-Return
/// starts a new line, and Shift-Tab turns plan mode on or off, as on the
/// desktop; the on-screen keyboard's Return stays a line break with the Send
/// button beside it. Images pasted or dropped on it attach to the message.
final class ComposerTextView: UITextView, UITextPasteDelegate {
    var onReturn: (() -> Void)?
    var onTogglePlan: (() -> Void)?
    /// Images pasted into the message, which attach to it instead of going into the text.
    var onPasteImages: (([UIImage]) -> Void)?

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        // Text as before, and images too, which the paste delegate turns into attachments.
        let configuration = pasteConfiguration ?? UIPasteConfiguration()
        configuration.addTypeIdentifiers(forAccepting: UIImage.self)
        pasteConfiguration = configuration
        pasteDelegate = self
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func textPasteConfigurationSupporting(_ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
                                          transform item: any UITextPasteItem) {
        let provider = item.itemProvider
        guard onPasteImages != nil, provider.canLoadObject(ofClass: UIImage.self),
              !provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) else {
            item.setDefaultResult()
            return
        }
        item.setNoResult()
        _ = provider.loadObject(ofClass: UIImage.self) { [weak self] image, _ in
            guard let image = image as? UIImage else { return }
            Task { @MainActor in self?.onPasteImages?([image]) }
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), onPasteImages != nil, Self.pastesImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let board = UIPasteboard.general
        guard let onPasteImages, Self.pastesImages, let images = board.images, !images.isEmpty else { return super.paste(sender) }
        onPasteImages(images)
    }

    /// The pasteboard holds images and no text, which would paste as usual.
    private static var pastesImages: Bool { UIPasteboard.general.hasImages && !UIPasteboard.general.hasStrings }

    override var keyCommands: [UIKeyCommand]? {
        let send = UIKeyCommand(title: "Send", action: #selector(returnPressed), input: "\r")
        send.wantsPriorityOverSystemBehavior = true
        let newline = UIKeyCommand(title: "New Line", action: #selector(newLine), input: "\r", modifierFlags: .shift)
        newline.wantsPriorityOverSystemBehavior = true
        let plan = UIKeyCommand(title: "Plan Mode", action: #selector(togglePlan), input: "\t", modifierFlags: .shift)
        plan.wantsPriorityOverSystemBehavior = true
        return [send, newline, plan]
    }

    @objc private func returnPressed() { onReturn?() }
    @objc private func newLine() { insertText("\n") }
    @objc private func togglePlan() { onTogglePlan?() }
}

/// Where an attachment comes from.
enum AttachmentSource {
    case photos, camera, files
}

/// The composer in a glass card: attached files, the message, then one row
/// with Attach, the plan mode chip, one button for the model picker,
/// and one button that is Send for a draft, Stop while the agent works with
/// nothing to send, and Dictate otherwise. While the agent works, Stop stays
/// beside Send as you type a follow-up.
final class AgentComposerView: UIView, UITextViewDelegate {
    private static let minimumTextHeight: CGFloat = 44
    private static let controlSize: CGFloat = 44

    private let glass = UIVisualEffectView(effect: UIGlassEffect())
    private let attachmentStrip = UIScrollView()
    private let attachmentStack = UIStackView()
    private let text = ComposerTextView()
    private let placeholder = UILabel()
    private let attach = UIButton(configuration: .gray())
    private let plan = UIButton(configuration: .tinted())
    private let model = UIButton(configuration: .plain())
    private let context = UIButton(configuration: .plain())
    private let primary = UIButton(configuration: .prominentGlass())
    private let stop = UIButton(configuration: .glass())
    private let dictation = AgentDictation()
    private var heightConstraint: NSLayoutConstraint!
    private weak var controller: AgentChatController?
    private struct Logo: Equatable {
        var kind: AgentChatProvider
        var accent: String?
    }
    private var shownLogo: Logo?
    private var shownDraft = -1
    private var shownAttachments: [String] = []
    var onAttach: ((AttachmentSource) -> Void)?
    /// Shows the model picker sheet, for what the model menu leaves out.
    var onPickModel: (() -> Void)?
    /// The text or the caret moved, so `/` and `@` suggestions can follow.
    var onEditing: ((String, NSRange) -> Void)?
    /// Return from a hardware keyboard; true when the pane took it, as to choose a suggestion.
    var onReturnKey: (() -> Bool)?
    /// Images pasted into the message.
    var onPasteImages: (([UIImage]) -> Void)? {
        get { text.onPasteImages }
        set { text.onPasteImages = newValue }
    }
    /// Something went wrong that the pane should say, such as dictation failing.
    var onProblem: ((String) -> Void)?

    private enum Action { case send, stop, dictate }

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.cornerConfiguration = .uniformCorners(radius: .fixed(26))
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        attachmentStack.axis = .horizontal
        attachmentStack.spacing = 8
        attachmentStack.translatesAutoresizingMaskIntoConstraints = false
        attachmentStrip.showsHorizontalScrollIndicator = false
        attachmentStrip.clipsToBounds = false
        attachmentStrip.isHidden = true
        attachmentStrip.addSubview(attachmentStack)

        text.font = .preferredFont(forTextStyle: .body)
        text.adjustsFontForContentSizeCategory = true
        text.backgroundColor = .clear
        text.delegate = self
        text.textContainerInset = UIEdgeInsets(top: 10, left: 4, bottom: 6, right: 4)
        text.accessibilityLabel = "Message"
        text.onReturn = { [weak self] in
            if self?.onReturnKey?() == true { return }
            self?.sendNow()
        }
        text.onTogglePlan = { [weak self] in self?.controller?.togglePlanMode() }
        placeholder.font = .preferredFont(forTextStyle: .body)
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.textColor = .placeholderText
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        text.addSubview(placeholder)

        attach.configuration?.image = UIImage(systemName: "plus",
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .medium))
        attach.configuration?.baseForegroundColor = .label
        attach.configuration?.cornerStyle = .capsule
        attach.showsMenuAsPrimaryAction = true
        // Built as it opens, so Plan Mode shows whether it's on.
        attach.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.attachMenu() ?? [])
        }])
        attach.accessibilityLabel = "Attach and options"

        // The chip says plan mode is on; tapping it turns it off.
        plan.configuration?.title = "Plan"
        plan.configuration?.image = UIImage(systemName: "xmark",
                                            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold))
        plan.configuration?.imagePlacement = .trailing
        plan.configuration?.imagePadding = 6
        plan.configuration?.cornerStyle = .capsule
        plan.configuration?.buttonSize = .small
        plan.accessibilityLabel = "Plan mode"
        plan.accessibilityHint = "Turns plan mode off"
        plan.isHidden = true
        plan.addAction(UIAction { [weak self] _ in self?.controller?.togglePlanMode() }, for: .primaryActionTriggered)

        model.configuration?.baseForegroundColor = .label
        model.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
        model.configuration?.imagePadding = 6
        model.configuration?.titleLineBreakMode = .byTruncatingTail
        model.showsMenuAsPrimaryAction = true
        // Built as it opens, so models that loaded since are in it.
        model.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.modelMenu() ?? [])
        }])
        model.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        context.configuration?.baseForegroundColor = .secondaryLabel
        context.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6)
        context.configuration?.imagePadding = 4
        context.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .caption1)
        context.showsMenuAsPrimaryAction = true
        context.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.contextMenu() ?? [])
        }])
        context.isHidden = true
        context.setContentHuggingPriority(.required, for: .horizontal)
        context.setContentCompressionResistancePriority(.required, for: .horizontal)

        primary.configuration?.cornerStyle = .capsule
        primary.tintColor = .label
        primary.addAction(UIAction { [weak self] _ in self?.performPrimary() }, for: .primaryActionTriggered)
        stop.configuration?.cornerStyle = .capsule
        stop.configuration?.image = UIImage(systemName: "stop.fill", withConfiguration: UIImage.SymbolConfiguration(weight: .semibold))
        stop.configuration?.baseForegroundColor = .label
        stop.accessibilityLabel = "Stop"
        stop.isHidden = true
        stop.addAction(UIAction { [weak self] _ in self?.interrupt() }, for: .primaryActionTriggered)
        dictation.onChange = { [weak self] in self?.refreshPrimary() }
        dictation.onText = { [weak self] heard in self?.insertDictation(heard) }
        dictation.onError = { [weak self] message in self?.onProblem?(message) }

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bar = UIStackView(arrangedSubviews: [attach, plan, spacer, context, model, stop, primary])
        bar.axis = .horizontal
        bar.alignment = .center
        bar.spacing = 6

        let content = UIStackView(arrangedSubviews: [attachmentStrip, text, bar])
        content.axis = .vertical
        content.spacing = 2
        content.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(content)

        // The round controls keep their size, so what's in them stops growing with the text.
        for control in [attach, model, context, primary, stop] { control.maximumContentSizeCategory = .accessibilityMedium }
        // Another text size needs another height, and leaves the placeholder different room.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _: UITraitCollection) in
            self.setNeedsLayout()
        }

        heightConstraint = text.heightAnchor.constraint(equalToConstant: Self.minimumTextHeight)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 6),
            content.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -6),
            content.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 8),
            content.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -6),
            attachmentStrip.heightAnchor.constraint(equalToConstant: 64),
            attachmentStack.topAnchor.constraint(equalTo: attachmentStrip.contentLayoutGuide.topAnchor, constant: 4),
            attachmentStack.bottomAnchor.constraint(equalTo: attachmentStrip.contentLayoutGuide.bottomAnchor),
            attachmentStack.leadingAnchor.constraint(equalTo: attachmentStrip.contentLayoutGuide.leadingAnchor, constant: 4),
            attachmentStack.trailingAnchor.constraint(equalTo: attachmentStrip.contentLayoutGuide.trailingAnchor, constant: -4),
            attachmentStack.heightAnchor.constraint(equalTo: attachmentStrip.frameLayoutGuide.heightAnchor, constant: -4),
            heightConstraint,
            placeholder.leadingAnchor.constraint(equalTo: text.leadingAnchor, constant: 9),
            placeholder.topAnchor.constraint(equalTo: text.topAnchor, constant: 10),
            attach.widthAnchor.constraint(equalToConstant: Self.controlSize),
            attach.heightAnchor.constraint(equalToConstant: Self.controlSize),
            model.heightAnchor.constraint(equalToConstant: Self.controlSize),
            context.heightAnchor.constraint(equalToConstant: Self.controlSize),
            context.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.controlSize),
            primary.widthAnchor.constraint(equalToConstant: Self.controlSize),
            primary.heightAnchor.constraint(equalToConstant: Self.controlSize),
            stop.widthAnchor.constraint(equalToConstant: Self.controlSize),
            stop.heightAnchor.constraint(equalToConstant: Self.controlSize),
        ])
        refreshPrimary()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func update(_ controller: AgentChatController) {
        self.controller = controller
        if controller.draftGeneration != shownDraft {
            shownDraft = controller.draftGeneration
            text.text = controller.draft.text
            textViewDidChange(text)
        }
        showAttachments(controller.draft.attachments)
        text.isEditable = controller.draftRestored
        let provider = controller.selectedProvider
        let selected = controller.selectedModel
        let name = selected?.title ?? provider.title
        let effort = selected?.reasoningEfforts.isEmpty == false
            ? (controller.effort ?? selected?.defaultReasoningEffort)?.title : nil
        var title = AttributedString(name)
        // As the Mac's model button: the effort after the name, muted, or auto when the agent picks.
        var detail = AttributedString(" \((effort ?? "auto").lowercased())")
        detail.foregroundColor = .secondaryLabel
        title += detail
        title.font = .preferredFont(forTextStyle: .subheadline)
        if model.configuration?.attributedTitle != title { model.configuration?.attributedTitle = title }
        // The account's accent color rides on the logo, so the one in use is clear.
        let logo = Logo(kind: provider.kind, accent: provider.accentColor)
        if logo != shownLogo {
            shownLogo = logo
            model.configuration?.image = AgentLogo.image(provider, side: 20, scale: AppIcon.inlineScale)
        }
        model.accessibilityLabel = "Agent, model and reasoning effort"
        model.accessibilityValue = [provider.title, selected?.title, effort].compactMap { $0 }.joined(separator: ", ")
        plan.isHidden = !controller.planMode
        plan.isEnabled = controller.status == .idle || controller.status == .failed
        showContext(controller.contextMeter)
        refreshPrimary()
    }

    /// How full the model's context is, as a short label that turns orange when nearly full.
    private func showContext(_ meter: AgentContextMeter?) {
        context.isHidden = meter == nil
        guard let meter else { return }
        var title = AttributedString(meter.shortLabel)
        title.font = UIFontMetrics(forTextStyle: .caption1)
            .scaledFont(for: .monospacedDigitSystemFont(ofSize: 12, weight: .medium))
        if context.configuration?.attributedTitle != title { context.configuration?.attributedTitle = title }
        context.configuration?.image = UIImage(systemName: meter.isNearlyFull ? "gauge.with.dots.needle.100percent"
                                                   : "gauge.with.dots.needle.33percent")
        context.configuration?.baseForegroundColor = meter.isNearlyFull ? .systemOrange : .secondaryLabel
        context.accessibilityLabel = "Context"
        context.accessibilityValue = meter.summary
    }

    private func contextMenu() -> [UIMenuElement] {
        guard let controller, let meter = controller.contextMeter else { return [] }
        let compact = UIAction(title: "Compact Conversation", image: UIImage(systemName: "arrow.down.right.and.arrow.up.left"),
                               attributes: controller.canCompact ? [] : .disabled) { [weak controller] _ in controller?.compact() }
        compact.subtitle = "Summarizes the conversation so far to free context"
        return [UIMenu(title: meter.summary, options: .displayInline, children: [compact])]
    }

    /// The model, its reasoning effort and, with more than one, the agent, each saying what
    /// is chosen; then the full picker for accounts and sign-in details.
    private func modelMenu() -> [UIMenuElement] {
        guard let controller else { return [] }
        var choices: [UIMenuElement] = []
        let provider = controller.selectedProvider
        let current = controller.effectiveModel
        if let models = controller.models[provider.id], !models.isEmpty {
            let menu = UIMenu(title: "Model", image: UIImage(systemName: "cpu"), children: models.map { model in
                UIAction(title: model.title, state: model.id == current ? .on : .off) { [weak controller] _ in
                    guard let controller else { return }
                    controller.select(provider: controller.selectedProvider, model: model.id)
                }
            })
            menu.subtitle = models.first { $0.id == current }?.title ?? current
            choices.append(menu)
        } else if !controller.providers.isEmpty {
            let note = controller.models[provider.id] == nil ? "Loading Models…" : "No Models Reported"
            choices.append(UIAction(title: note, image: UIImage(systemName: "cpu"), attributes: .disabled) { _ in })
        }
        if let model = controller.selectedModel, !model.reasoningEfforts.isEmpty {
            let chosen = controller.effort
            let auto = UIAction(title: model.defaultReasoningEffort.map { "Auto · \($0.title)" } ?? "Auto",
                                state: chosen == nil ? .on : .off) { [weak controller] _ in controller?.select(effort: nil) }
            let levels = model.reasoningEfforts.map { effort in
                UIAction(title: effort.title, state: chosen == effort ? .on : .off) { [weak controller] _ in
                    controller?.select(effort: effort)
                }
            }
            let menu = UIMenu(title: "Reasoning Effort", image: UIImage(systemName: "brain"), children: [auto] + levels)
            menu.subtitle = chosen?.title ?? auto.title
            choices.append(menu)
        }
        if controller.providers.count > 1 {
            let selected = controller.selection.providerKey
            let menu = UIMenu(title: "Agent", image: AgentLogo.image(provider, side: 20), children: controller.providers.map { provider in
                let action = UIAction(title: provider.title, image: AgentLogo.image(provider, side: 20),
                                      attributes: controller.canSelect(provider) ? [] : .disabled,
                                      state: provider.id == selected ? .on : .off) { [weak controller] _ in
                    guard provider.id != selected else { return }
                    controller?.select(provider: provider, model: nil)
                }
                action.subtitle = controller.unavailability(provider)?.badge ?? controller.account(provider)
                return action
            })
            menu.subtitle = provider.title
            choices.append(menu)
        }
        return [
            UIMenu(options: .displayInline, children: choices),
            UIAction(title: "More Options…", image: UIImage(systemName: "slider.horizontal.3")) { [weak self] _ in self?.onPickModel?() },
        ]
    }

    private func planAction(_ controller: AgentChatController) -> UIAction {
        let free = controller.status == .idle || controller.status == .failed
        let action = UIAction(title: "Plan Mode", image: UIImage(systemName: "list.bullet.clipboard"),
                              attributes: free ? [] : .disabled, state: controller.planMode ? .on : .off) {
            [weak controller] _ in controller?.togglePlanMode()
        }
        action.subtitle = free ? "Plans before changing anything" : "Changes after the current response"
        return action
    }

    /// Sends the typed message and attached files, if there are any.
    func sendNow() {
        guard hasDraft else { return }
        send()
    }

    /// Puts the cursor at the end of the message.
    func focus() {
        text.becomeFirstResponder()
        let end = text.endOfDocument
        text.selectedTextRange = text.textRange(from: end, to: end)
        text.scrollRangeToVisible(NSRange(location: (text.text as NSString).length, length: 0))
    }

    func stopDictating() {
        dictation.stop()
    }

    /// Writes `replacement` over `range` of the message, as a suggestion completing the
    /// token the caret is in, and leaves the caret after it.
    func replace(_ range: NSRange, with replacement: String) {
        let current = (text.text ?? "") as NSString
        guard range.location != NSNotFound, NSMaxRange(range) <= current.length else { return }
        text.textStorage.replaceCharacters(in: range, with: replacement)
        text.selectedRange = NSRange(location: range.location + (replacement as NSString).length, length: 0)
        textViewDidChange(text)
    }

    private func showAttachments(_ attachments: [AgentChatAttachment]) {
        let ids = attachments.map(\.id)
        guard ids != shownAttachments else { return }
        let added = ids.count > shownAttachments.count
        shownAttachments = ids
        attachmentStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for attachment in attachments {
            attachmentStack.addArrangedSubview(AttachmentChip(attachment) { [weak self] id in self?.remove(id) })
        }
        attachmentStrip.isHidden = attachments.isEmpty
        refreshPrimary()
        guard added else { return }
        layoutIfNeeded()
        let end = attachmentStrip.contentSize.width - attachmentStrip.bounds.width
        attachmentStrip.setContentOffset(CGPoint(x: max(0, end), y: 0), animated: true)
    }

    private func remove(_ id: String) {
        guard let controller else { return }
        controller.detach(id)
        showAttachments(controller.draft.attachments)
    }

    private var hasDraft: Bool {
        !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !shownAttachments.isEmpty
    }

    private func attachMenu() -> [UIMenuElement] {
        var actions = [UIAction(title: "Photos", image: UIImage(systemName: "photo.on.rectangle")) { [weak self] _ in
            self?.onAttach?(.photos)
        }]
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            actions.append(UIAction(title: "Camera", image: UIImage(systemName: "camera")) { [weak self] _ in
                self?.onAttach?(.camera)
            })
        }
        actions.append(UIAction(title: "Files", image: UIImage(systemName: "folder")) { [weak self] _ in
            self?.onAttach?(.files)
        })
        var elements: [UIMenuElement] = [UIMenu(options: .displayInline, children: actions)]
        if let controller { elements.append(UIMenu(options: .displayInline, children: [planAction(controller)])) }
        return elements
    }

    /// Which action the one button offers: Send for a draft, which queues while
    /// the agent works; Stop while it works with nothing to send, or while a
    /// message is on its way; Dictate otherwise.
    private var action: Action {
        let dictating = dictation.state != .idle
        let submitting = controller?.submitting == true
        if hasDraft && !dictating && !submitting { return .send }
        if controller?.isBusy == true && !dictating { return .stop }
        return .dictate
    }

    private func performPrimary() {
        switch action {
        case .send:
            send()
        case .stop:
            interrupt()
        case .dictate:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            dictation.toggle()
        }
    }

    /// Stops the agent and pauses its queue; the draft stays.
    private func interrupt() {
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        controller?.interrupt()
    }

    private func send() {
        guard let controller, controller.canSend, !controller.busy else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        controller.draftChanged(text: text.text ?? "")
        // The keyboard stays up for the next message, as in Messages.
        controller.send()
    }

    /// Adds dictated words where the cursor is, spaced from the text around them.
    private func insertDictation(_ heard: String) {
        let current = text.text ?? ""
        let range = text.selectedRange.location <= (current as NSString).length
            ? text.selectedRange : NSRange(location: (current as NSString).length, length: 0)
        let before = (current as NSString).substring(to: range.location)
        let spaced = before.isEmpty || before.last?.isWhitespace == true ? heard : " " + heard
        text.textStorage.replaceCharacters(in: range, with: spaced)
        text.selectedRange = NSRange(location: range.location + (spaced as NSString).length, length: 0)
        textViewDidChange(text)
    }

    private func refreshPrimary() {
        let action = action
        let listening = dictation.state != .idle
        let symbol: String
        let label: String
        switch action {
        case .send: (symbol, label) = ("arrow.up", "Send")
        case .stop: (symbol, label) = ("stop.fill", "Stop")
        case .dictate: (symbol, label) = (listening ? "waveform.circle.fill" : "waveform", listening ? "Finish Dictation" : "Dictate")
        }
        // Dark on the light button: prominent glass would draw the glyph in its own light color.
        let ink: UIColor = listening ? .white : .systemBackground
        primary.configuration?.image = UIImage(systemName: symbol,
                                               withConfiguration: UIImage.SymbolConfiguration(weight: .semibold))?
            .withTintColor(ink, renderingMode: .alwaysOriginal)
        primary.tintColor = listening ? .tintColor : .label
        primary.accessibilityLabel = label
        primary.isEnabled = controller?.canSend != false || action == .stop
        let showsStop = action == .send && controller?.isBusy == true
        if stop.isHidden == showsStop { stop.isHidden = !showsStop }
        if listening {
            primary.imageView?.addSymbolEffect(.pulse, options: .repeat(.continuous))
        } else {
            primary.imageView?.removeAllSymbolEffects()
        }
        self.listening = listening
        updatePlaceholder()
        placeholder.isHidden = !text.text.isEmpty
    }

    private var listening = false

    /// The Mac's prompt, shortened until it fits: what to type, then where @ and / lead.
    private func updatePlaceholder() {
        guard !listening else {
            placeholder.text = "Listening…"
            return
        }
        let room = text.bounds.width - 18
        let font = placeholder.font ?? .preferredFont(forTextStyle: .body)
        let choices = ["Ask anything · @ for context, / for commands", "Ask anything · @ or /", "Ask anything"]
        let fitting = choices.first { ($0 as NSString).size(withAttributes: [.font: font]).width <= room } ?? choices[choices.count - 1]
        if placeholder.text != fitting { placeholder.text = fitting }
    }

    /// The text size the message field was last measured for.
    private var fittedTextSize: UIContentSizeCategory?

    override func layoutSubviews() {
        super.layoutSubviews()
        // By now the field has its new font, which it doesn't yet when the text size changes.
        if fittedTextSize != traitCollection.preferredContentSizeCategory, text.bounds.width > 0 {
            fittedTextSize = traitCollection.preferredContentSizeCategory
            fitHeight()
        }
        updatePlaceholder()
    }

    /// Grows the message field with its text, up to six lines.
    private func fitHeight() {
        let fitting = text.sizeThatFits(CGSize(width: text.bounds.width, height: .greatestFiniteMagnitude)).height
        let maximum = (text.font?.lineHeight ?? 20) * 6 + 16
        heightConstraint.constant = min(max(Self.minimumTextHeight, fitting), maximum)
        text.isScrollEnabled = fitting > maximum
    }

    func textViewDidChange(_ textView: UITextView) {
        fitHeight()
        controller?.draftChanged(text: textView.text ?? "")
        refreshPrimary()
        onEditing?(textView.text ?? "", textView.selectedRange)
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        onEditing?(textView.text ?? "", textView.selectedRange)
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        onEditing?(textView.text ?? "", NSRange(location: NSNotFound, length: 0))
    }
}

/// An attached file above the message: a photo's thumbnail, or a file's
/// icon and name, with a button that takes it off.
private final class AttachmentChip: UIView {
    let id: String

    init(_ attachment: AgentChatAttachment, onRemove: @escaping (String) -> Void) {
        id = attachment.id
        super.init(frame: .zero)
        let card = UIView()
        card.backgroundColor = .tertiarySystemFill
        card.layer.cornerRadius = 12
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        let image = attachment.mimeType.hasPrefix("image/")
            ? SafeImage.thumbnail(attachment.data, maxPixelSize: 336).map { UIImage(cgImage: $0, scale: 3, orientation: .up) } : nil
        if let image {
            let view = UIImageView(image: image)
            view.contentMode = .scaleAspectFill
            view.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(view)
            NSLayoutConstraint.activate([
                card.widthAnchor.constraint(equalTo: card.heightAnchor),
                view.topAnchor.constraint(equalTo: card.topAnchor),
                view.bottomAnchor.constraint(equalTo: card.bottomAnchor),
                view.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            ])
        } else {
            let icon = UIImageView(image: FileIcon.image(for: attachment.name, mimeType: attachment.mimeType, side: 20))
            icon.setContentHuggingPriority(.required, for: .horizontal)
            let name = UILabel()
            name.text = attachment.name
            name.font = .preferredFont(forTextStyle: .footnote)
            name.lineBreakMode = .byTruncatingMiddle
            let size = UILabel()
            size.text = ByteCountFormatter.string(fromByteCount: Int64(attachment.data.count), countStyle: .file)
            size.font = .preferredFont(forTextStyle: .caption2)
            size.textColor = .secondaryLabel
            let labels = UIStackView(arrangedSubviews: [name, size])
            labels.axis = .vertical
            let row = UIStackView(arrangedSubviews: [icon, labels])
            row.alignment = .center
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(row)
            NSLayoutConstraint.activate([
                card.widthAnchor.constraint(lessThanOrEqualToConstant: 180),
                row.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
                row.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -22),
                row.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            ])
        }

        let remove = UIButton(configuration: .filled())
        remove.configuration?.image = UIImage(systemName: "xmark",
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .bold))
        remove.configuration?.cornerStyle = .capsule
        remove.configuration?.baseBackgroundColor = .systemGray
        remove.configuration?.baseForegroundColor = .white
        remove.configuration?.contentInsets = .zero
        remove.accessibilityLabel = "Remove \(attachment.name)"
        remove.translatesAutoresizingMaskIntoConstraints = false
        remove.addAction(UIAction { _ in onRemove(attachment.id) }, for: .primaryActionTriggered)
        addSubview(remove)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            remove.centerXAnchor.constraint(equalTo: card.trailingAnchor, constant: -4),
            remove.centerYAnchor.constraint(equalTo: card.topAnchor, constant: 4),
            remove.widthAnchor.constraint(equalToConstant: 20),
            remove.heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The remove button sits partly outside the chip and still takes taps.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -10, dy: -10).contains(point)
    }
}
