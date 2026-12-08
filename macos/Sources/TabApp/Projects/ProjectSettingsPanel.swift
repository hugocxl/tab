import AppKit
import Combine
import TabClient
import TabCore
import TabProtocol

/// Which agents a model choice is for.
enum ProjectAgentRole: Sendable {
    case coordinator, threads
}

/// One choice of a provider popup: a provider the server runs, by its ID and kind.
struct ProjectProviderChoice: Equatable {
    let id: String
    let kind: AgentChatProvider
    let title: String
}

/// The rules behind the Settings panel's model popups, kept apart from the views so
/// they can be tested.
enum ProjectModelRules {
    /// The enabled providers, in the server's order.
    static func providers(_ state: AgentProvidersState?) -> [ProjectProviderChoice] {
        (state?.settings.providers ?? []).filter(\.enabled).map {
            ProjectProviderChoice(id: $0.id, kind: $0.kind, title: $0.title)
        }
    }

    /// The choice the project's provider and provider ID stand for: the matching ID, else
    /// the first provider of the kind.
    static func selected(_ choices: [ProjectProviderChoice], kind: AgentChatProvider?,
                         id: String?) -> ProjectProviderChoice? {
        guard let kind else { return nil }
        if let id, let match = choices.first(where: { $0.id == id }) { return match }
        return choices.first { $0.kind == kind }
    }

    /// The efforts to offer: the chosen model's, else the provider's default model's.
    static func efforts(_ models: [AgentModelDescriptor], model: String?) -> [AgentReasoningEffort] {
        let descriptor = model.flatMap { id in models.first { $0.id == id } } ?? models.first(where: \.isDefault)
        return descriptor?.reasoningEfforts ?? []
    }

    /// The change that picks `choice` for `role`; a new provider returns to its default model.
    static func providerUpdate(_ project: ProjectId, role: ProjectAgentRole,
                               choice: ProjectProviderChoice) -> CoordinatedProjectUpdate {
        switch role {
        case .coordinator:
            CoordinatedProjectUpdate(project: project, coordinatorProvider: choice.kind, coordinatorProviderID: choice.id,
                                     clearCoordinatorModel: true)
        case .threads:
            CoordinatedProjectUpdate(project: project, threadProvider: choice.kind, threadProviderID: choice.id,
                                     clearThreadModel: true)
        }
    }

    /// The change that picks `model`, or returns to the default with nil.
    static func modelUpdate(_ project: ProjectId, role: ProjectAgentRole, model: String?) -> CoordinatedProjectUpdate {
        switch (role, model) {
        case (.coordinator, let model?): CoordinatedProjectUpdate(project: project, coordinatorModel: model)
        case (.coordinator, nil): CoordinatedProjectUpdate(project: project, clearCoordinatorModel: true)
        case (.threads, let model?): CoordinatedProjectUpdate(project: project, threadModel: model)
        case (.threads, nil): CoordinatedProjectUpdate(project: project, clearThreadModel: true)
        }
    }

    /// The changes that pick `effort` with `model`. Returning to the default effort clears both
    /// and then sets the model again, since the protocol clears them together.
    static func effortUpdates(_ project: ProjectId, role: ProjectAgentRole, model: String?,
                              effort: AgentReasoningEffort?) -> [CoordinatedProjectUpdate] {
        if let effort {
            switch role {
            case .coordinator: return [CoordinatedProjectUpdate(project: project, coordinatorEffort: effort)]
            case .threads: return [CoordinatedProjectUpdate(project: project, threadEffort: effort)]
            }
        }
        var updates = [modelUpdate(project, role: role, model: nil)]
        if let model { updates.append(modelUpdate(project, role: role, model: model)) }
        return updates
    }
}

/// The Settings tab of a coordinated project: its name, icon and purpose, the models its
/// coordinator and threads run, and archiving or deleting it.
@MainActor
final class ProjectSettingsPanelContent: RightPanelContent {
    let panelId = ProjectPanelRegistry.settingsId
    let view: NSView

    private let model: AppModel
    private let callbacks: ProjectPanelCallbacks
    private let card = NativePanelCard()
    private let footer = RightSidebarFooter()
    private let spinner = Spinner()
    private var refreshButton: ChromeButton?
    private let message = NativeMessageView()
    private let scroll = ScrollView()
    private let stack = NSStackView()

    // General
    private let generalCard = ProjectCardView()
    private let nameField = NSTextField(string: "")
    private let iconGrid = ProjectIconGrid()
    private let hostValue = makeLabel("", font: AppFont.body)
    private let descriptionBox = ProjectTextBox(placeholder: "Describe the project in a few sentences.")
    private let descriptionStatus = makeLabel("", font: AppFont.footnote)
    private let descriptionSave = PillButton("Save", style: .plain)
    // Models
    private let modelsCard = ProjectCardView()
    private let coordinatorPopups = ProjectModelPopups()
    private let threadPopups = ProjectModelPopups()
    private let autoContinue = NSSwitch()
    // Danger zone
    private let dangerCard = ProjectCardView()
    private let archiveButton = PillButton("Archive Project")
    private let deleteButton = PillButton("Delete Project…", style: .destructive)

    private lazy var reloader = ProjectReloadCoalescer { [weak self] in await self?.load() }
    private var changes: AnyCancellable?

    private(set) var target: ProjectPanelTarget?
    private(set) var snapshot: CoordinatedProjectSnapshot?
    private var providers: AgentProvidersState?
    /// Each provider ID's models, as the server last listed them.
    private var catalogs: [String: [AgentModelDescriptor]] = [:]
    private var loadingCatalogs: Set<String> = []
    private var failure: String?
    private var visible = false
    private var nameDirty = false
    private var descriptionDirty = false

    init(model: AppModel, callbacks: ProjectPanelCallbacks) {
        self.model = model
        self.callbacks = callbacks
        view = card
        build()
        projectDidChange(model.currentProject)
    }

    private func build() {
        let theme = model.theme
        card.theme = theme
        card.drawsCard = false
        card.setAccessibilityLabel("Project Settings")
        footer.theme = theme
        footer.title = "Project Settings"
        refreshButton = footer.addButton(.refresh, label: "Refresh") { [weak self] in self?.reload() }
        spinner.isHidden = true
        footer.setSpinner(spinner)
        message.theme = theme
        message.isHidden = true

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Metrics.gutter
        stack.edgeInsets = NSEdgeInsets(top: 0, left: RightSidebarFooter.innerInset, bottom: Metrics.gutter,
                                        right: RightSidebarFooter.outerInset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.content.addSubview(stack)
        stack.pinEdges(to: scroll.content)
        for section in [generalCard, modelsCard, dangerCard] {
            section.theme = theme
            stack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: stack.widthAnchor,
                                           constant: -(stack.edgeInsets.left + stack.edgeInsets.right)).isActive = true
        }
        buildGeneral()
        buildModels()
        buildDanger()

        for subview in [scroll, message, footer] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(subview)
        }
        for subview in [scroll, message] as [NSView] {
            NSLayoutConstraint.activate([
                subview.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                subview.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                subview.topAnchor.constraint(equalTo: card.topAnchor),
                subview.bottomAnchor.constraint(equalTo: footer.topAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            footer.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        card.onColorsChange = { [weak self] in self?.render() }
        render()
    }

    private func buildGeneral() {
        let theme = model.theme
        generalCard.add(projectCardHeader("General", theme: theme))
        nameField.font = AppFont.body
        nameField.bezelStyle = .roundedBezel
        nameField.placeholderString = "Project name"
        nameField.setAccessibilityLabel("Name")
        nameField.target = self
        nameField.action = #selector(nameCommitted)
        nameField.translatesAutoresizingMaskIntoConstraints = false
        nameField.delegate = nameDelegate
        nameDelegate.onChange = { [weak self] in self?.nameDirty = true }
        nameDelegate.onEnd = { [weak self] in self?.saveName() }
        generalCard.add(labeled("Name", nameField))

        iconGrid.theme = theme
        iconGrid.onSelect = { [weak self] id in self?.saveIcon(id) }
        generalCard.add(labeled("Icon", iconGrid))

        hostValue.textColor = theme.fg
        hostValue.lineBreakMode = .byTruncatingTail
        let hostLabel = makeLabel("Host", font: AppFont.small, color: theme.fgMuted)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let hostRow = NSStackView(views: [hostLabel, spacer, hostValue])
        hostRow.orientation = .horizontal
        generalCard.add(hostRow)

        descriptionBox.theme = theme
        descriptionBox.heightAnchor.constraint(equalToConstant: 96).isActive = true
        descriptionBox.onChange = { [weak self] _ in
            self?.descriptionDirty = true
            self?.updateDescriptionStatus()
        }
        descriptionBox.textView.onSave = { [weak self] in self?.saveDescription() }
        descriptionBox.textView.onEndEditing = { [weak self] in self?.saveDescription() }
        descriptionStatus.textColor = theme.fgMuted
        descriptionSave.controlSize = .small
        descriptionSave.isHidden = true
        descriptionSave.onPress = { [weak self] in self?.saveDescription() }
        let title = makeLabel("What do you want to work on?", font: AppFont.small, color: theme.fgMuted)
        let gap = NSView()
        gap.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let descriptionHeader = NSStackView(views: [title, gap, descriptionStatus, descriptionSave])
        descriptionHeader.orientation = .horizontal
        descriptionHeader.alignment = .centerY
        let column = NSStackView(views: [descriptionHeader, descriptionBox])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        for view in [descriptionHeader, descriptionBox] {
            view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        generalCard.add(column)
    }

    private let nameDelegate = ProjectFieldDelegate()

    private func buildModels() {
        let theme = model.theme
        modelsCard.add(projectCardHeader("Models", theme: theme))
        for (role, popups, title) in [(ProjectAgentRole.coordinator, coordinatorPopups, "Coordinator"),
                                      (.threads, threadPopups, "Threads")] {
            popups.theme = theme
            popups.onProvider = { [weak self] choice in self?.chooseProvider(choice, role: role) }
            popups.onModel = { [weak self] model in self?.chooseModel(model, role: role) }
            popups.onEffort = { [weak self] effort in self?.chooseEffort(effort, role: role) }
            modelsCard.add(makeLabel(title, font: AppFont.bodyMedium, color: theme.fg))
            modelsCard.add(popups)
        }
        autoContinue.target = self
        autoContinue.action = #selector(autoContinueChanged)
        autoContinue.controlSize = .small
        autoContinue.setAccessibilityLabel("Continue threads automatically when usage limits reset")
        let label = projectHint("Continue threads automatically when usage limits reset", theme: theme)
        label.textColor = theme.fg
        let row = NSStackView(views: [label, autoContinue])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Metrics.gutter
        modelsCard.add(row)
    }

    private func buildDanger() {
        let theme = model.theme
        dangerCard.add(projectCardHeader("Danger zone", theme: theme))
        dangerCard.add(projectHint("Archived projects stay on disk and leave the sidebar's main list.", theme: theme))
        archiveButton.onPress = { [weak self] in self?.toggleArchived() }
        deleteButton.onPress = { [weak self] in
            guard let target = self?.target else { return }
            self?.callbacks.onRequestDeleteProject(target.id)
        }
        let row = NSStackView(views: [archiveButton, deleteButton])
        row.orientation = .horizontal
        row.spacing = Metrics.gutter
        dangerCard.add(row)
    }

    private func labeled(_ title: String, _ control: NSView) -> NSView {
        let label = makeLabel(title, font: AppFont.small, color: model.theme.fgMuted)
        let column = NSStackView(views: [label, control])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        control.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        return column
    }

    // MARK: RightPanelContent

    func projectDidChange(_ project: Project?) {
        let next = ProjectPanelTarget(project)
        guard next != target else { return }
        saveName()
        saveDescription()
        target = next
        snapshot = nil
        providers = nil
        catalogs = [:]
        loadingCatalogs = []
        failure = nil
        nameDirty = false
        descriptionDirty = false
        descriptionBox.string = ""
        render()
        if visible { reload() }
    }

    func didShow() {
        visible = true
        changes = model.changes.sink { [weak self] changes in
            guard let self, changes.contains(.state) else { return }
            if ProjectPanelTarget(self.model.currentProject) != self.target {
                self.projectDidChange(self.model.currentProject)
            }
        }
        reload()
    }

    func didHide() {
        visible = false
        changes = nil
        saveName()
        saveDescription()
    }

    func focusContent() {
        view.window?.makeFirstResponder(nameField)
    }

    // MARK: Loading

    func reload() {
        guard target != nil else { return }
        reloader.request()
    }

    private func load() async {
        guard let target else { return }
        guard let client = model.sideClient(for: target.id) else {
            if snapshot == nil { failure = "Connecting…" }
            render()
            return
        }
        setBusy(true)
        defer { setBusy(false) }
        do {
            let next = try await client.projectSnapshot(.read(project: target.id))
            guard self.target == target else { return }
            apply(next)
        } catch {
            guard self.target == target else { return }
            failure = ProjectFormat.error(error)
            render()
            return
        }
        do {
            let state = try await client.agentProviders()
            guard self.target == target else { return }
            providers = state
            catalogs = [:]
            render()
        } catch {
            // Without the list the popups offer only what the project already uses.
        }
    }

    private func apply(_ next: CoordinatedProjectSnapshot) {
        guard let target else { return }
        snapshot = next
        failure = nil
        callbacks.onSnapshotUpdated(target.id, next)
        render()
    }

    private func setBusy(_ busy: Bool) {
        spinner.isHidden = !busy
        refreshButton?.isHidden = busy
    }

    /// Loads `choice`'s models once, then renders again.
    private func loadCatalog(_ choice: ProjectProviderChoice) {
        guard let target, catalogs[choice.id] == nil, !loadingCatalogs.contains(choice.id),
              let client = model.sideClient(for: target.id) else { return }
        loadingCatalogs.insert(choice.id)
        Task { @MainActor [weak self] in
            let request = AgentModelCatalogRequest(project: target.id, provider: choice.kind, providerID: choice.id)
            let models = (try? await client.agentModelCatalog(request))?.models ?? []
            guard let self, self.target == target else { return }
            self.loadingCatalogs.remove(choice.id)
            self.catalogs[choice.id] = models
            self.render()
        }
    }

    private func update(_ updates: [CoordinatedProjectUpdate], failing what: String) {
        guard let target, let client = model.sideClient(for: target.id) else {
            toast("Not connected to the project's computer.")
            return
        }
        for update in updates {
            do {
                try update.validate()
            } catch {
                toast("\(what): that value isn't allowed.")
                render()
                return
            }
        }
        Task { @MainActor [weak self] in
            do {
                var latest: CoordinatedProjectSnapshot?
                for update in updates {
                    latest = try await client.projectSnapshot(.update(update))
                }
                guard let self, self.target == target, let latest else { return }
                self.apply(latest)
            } catch {
                self?.toast("\(what): \(ProjectFormat.error(error))")
                self?.render()
            }
        }
    }

    private func toast(_ text: String) {
        model.presenter?.showToast(text, style: .error)
    }

    // MARK: Rendering

    var messageText: String { message.isHidden ? "" : message.text }

    private func render() {
        guard let target else {
            showMessage()
            message.setPlaceholder("No project open", detail: "Open a project to change its settings.", icon: .settings)
            return
        }
        guard let snapshot else {
            showMessage()
            message.set(failure ?? "Loading…")
            return
        }
        message.isHidden = true
        scroll.isHidden = false
        let config = snapshot.config
        if !nameDirty && view.window?.firstResponder !== nameField.currentEditor() { nameField.stringValue = config.name }
        iconGrid.selected = ProjectIconCatalog.icon(for: config.icon).rawValue
        hostValue.stringValue = model.projectHostName(for: target.serverId)
        if !descriptionDirty && !descriptionBox.isEditing { descriptionBox.string = config.description }
        updateDescriptionStatus()

        let choices = ProjectModelRules.providers(providers)
        renderPopups(coordinatorPopups, choices: choices, kind: config.coordinatorProvider,
                     id: config.coordinatorProviderID, model: config.coordinatorModel, effort: config.coordinatorEffort)
        renderPopups(threadPopups, choices: choices, kind: config.threadProvider,
                     id: config.threadProviderID, model: config.threadModel, effort: config.threadEffort)
        autoContinue.state = config.autoContinueOnReset ? .on : .off
        archiveButton.title = config.archived ? "Unarchive Project" : "Archive Project"
    }

    private func renderPopups(_ popups: ProjectModelPopups, choices: [ProjectProviderChoice], kind: AgentChatProvider?,
                              id: String?, model selectedModel: String?, effort: AgentReasoningEffort?) {
        var shown = choices
        let selected = ProjectModelRules.selected(choices, kind: kind, id: id)
        // A provider the server no longer lists still shows what the project uses.
        if selected == nil, let kind {
            shown.append(ProjectProviderChoice(id: id ?? kind.rawValue, kind: kind, title: id ?? kind.name))
        }
        let current = selected ?? kind.map { kind in shown.first { $0.kind == kind } } ?? nil
        let models = current.flatMap { catalogs[$0.id] } ?? []
        if let current { loadCatalog(current) }
        popups.update(providers: shown, selected: current, models: models, model: selectedModel,
                      efforts: ProjectModelRules.efforts(models, model: selectedModel), effort: effort)
    }

    private func showMessage() {
        message.isHidden = false
        scroll.isHidden = true
    }

    private func updateDescriptionStatus() {
        let count = descriptionBox.string.utf8.count
        let limit = CoordinatedProjectConfig.maxDescription
        descriptionStatus.stringValue = ProjectFormat.count(count, of: limit)
        descriptionStatus.textColor = count > limit ? model.theme.danger : model.theme.fgMuted
        descriptionSave.isHidden = !descriptionDirty
    }

    // MARK: Changes

    @objc private func nameCommitted() {
        saveName()
    }

    private func saveName() {
        guard nameDirty, let target, let snapshot else { return }
        nameDirty = false
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != snapshot.config.name else { return }
        guard !name.isEmpty else {
            nameField.stringValue = snapshot.config.name
            toast("A project needs a name.")
            return
        }
        update([CoordinatedProjectUpdate(project: target.id, name: name)], failing: "Couldn't rename the project")
    }

    private func saveIcon(_ id: String) {
        guard let target, snapshot?.config.icon != id else { return }
        update([CoordinatedProjectUpdate(project: target.id, icon: id)], failing: "Couldn't change the icon")
    }

    private func saveDescription() {
        guard descriptionDirty, let target, snapshot != nil else { return }
        let text = descriptionBox.string
        guard text.utf8.count <= CoordinatedProjectConfig.maxDescription else {
            toast("The description is too long to save.")
            return
        }
        descriptionDirty = false
        updateDescriptionStatus()
        update([CoordinatedProjectUpdate(project: target.id, description: text)], failing: "Couldn't save the description")
    }

    private func chooseProvider(_ choice: ProjectProviderChoice, role: ProjectAgentRole) {
        guard let target else { return }
        update([ProjectModelRules.providerUpdate(target.id, role: role, choice: choice)], failing: "Couldn't change the provider")
    }

    private func chooseModel(_ model: String?, role: ProjectAgentRole) {
        guard let target else { return }
        update([ProjectModelRules.modelUpdate(target.id, role: role, model: model)], failing: "Couldn't change the model")
    }

    private func chooseEffort(_ effort: AgentReasoningEffort?, role: ProjectAgentRole) {
        guard let target, let config = snapshot?.config else { return }
        let model = role == .coordinator ? config.coordinatorModel : config.threadModel
        update(ProjectModelRules.effortUpdates(target.id, role: role, model: model, effort: effort),
               failing: "Couldn't change the effort")
    }

    @objc private func autoContinueChanged() {
        guard let target else { return }
        update([CoordinatedProjectUpdate(project: target.id, autoContinueOnReset: autoContinue.state == .on)],
               failing: "Couldn't change auto-continue")
    }

    private func toggleArchived() {
        guard let target, let config = snapshot?.config else { return }
        update([CoordinatedProjectUpdate(project: target.id, archived: !config.archived)],
               failing: config.archived ? "Couldn't unarchive the project" : "Couldn't archive the project")
    }
}

// MARK: - Views

/// Reports a text field's edits and the end of its editing.
final class ProjectFieldDelegate: NSObject, NSTextFieldDelegate {
    var onChange: (() -> Void)?
    var onEnd: (() -> Void)?

    func controlTextDidChange(_ notification: Notification) { onChange?() }
    func controlTextDidEndEditing(_ notification: Notification) { onEnd?() }
}

/// The project icons as a grid of toggle buttons, the current one filled.
final class ProjectIconGrid: ThemedView {
    var onSelect: ((String) -> Void)?
    var selected = "layers" { didSet { if selected != oldValue { updateButtons() } } }
    private var buttons: [(id: String, button: ChromeButton)] = []
    static let columns = 6

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        buttons = ProjectIconCatalog.choices.map { choice in
            let button = ChromeButton(choice.icon, label: choice.label, side: 28, glyph: 15) { [weak self] _ in
                self?.selected = choice.id
                self?.onSelect?(choice.id)
            }
            return (choice.id, button)
        }
        var rows: [NSStackView] = []
        for start in stride(from: 0, to: buttons.count, by: Self.columns) {
            let slice = buttons[start ..< min(start + Self.columns, buttons.count)].map(\.button)
            let row = NSStackView(views: Array(slice))
            row.orientation = .horizontal
            row.spacing = 4
            rows.append(row)
        }
        let column = NSStackView(views: rows)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        addSubview(column)
        column.pinEdges(to: self)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Icon")
        updateButtons()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func updateButtons() {
        for (id, button) in buttons { button.isOn = id == selected }
    }
}

/// A provider, model and effort popup, each with its label.
final class ProjectModelPopups: ThemedView {
    var onProvider: ((ProjectProviderChoice) -> Void)?
    var onModel: ((String?) -> Void)?
    var onEffort: ((AgentReasoningEffort?) -> Void)?

    let providerPopup = NSPopUpButton()
    let modelPopup = NSPopUpButton()
    let effortPopup = NSPopUpButton()
    private var providers: [ProjectProviderChoice] = []
    private var providerHasDefault = false
    private var models: [AgentModelDescriptor] = []
    private var efforts: [AgentReasoningEffort] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        let grid = NSGridView(views: [
            [makeLabel("Provider", font: AppFont.small, color: theme.fgMuted), providerPopup],
            [makeLabel("Model", font: AppFont.small, color: theme.fgMuted), modelPopup],
            [makeLabel("Effort", font: AppFont.small, color: theme.fgMuted), effortPopup],
        ])
        grid.rowSpacing = 6
        grid.columnSpacing = Metrics.gutter
        grid.column(at: 0).xPlacement = .leading
        grid.rowAlignment = .firstBaseline
        grid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grid)
        grid.pinEdges(to: self)
        for (popup, label, action) in [(providerPopup, "Provider", #selector(providerChanged)),
                                       (modelPopup, "Model", #selector(modelChanged)),
                                       (effortPopup, "Effort", #selector(effortChanged))] {
            popup.controlSize = .small
            popup.font = AppFont.small
            popup.target = self
            popup.action = action
            popup.setAccessibilityLabel(label)
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Lists the choices with the current ones selected. Without a provider, only Default shows.
    func update(providers: [ProjectProviderChoice], selected: ProjectProviderChoice?, models: [AgentModelDescriptor],
                model: String?, efforts: [AgentReasoningEffort], effort: AgentReasoningEffort?) {
        self.providers = providers
        self.models = models
        self.efforts = efforts
        // The protocol can't return a project to the default provider, so Default only shows while it has none.
        providerHasDefault = selected == nil
        providerPopup.removeAllItems()
        if providerHasDefault { providerPopup.addItem(withTitle: "Default") }
        for choice in providers { providerPopup.addItem(withTitle: choice.title) }
        if let selected, let index = providers.firstIndex(of: selected) {
            providerPopup.selectItem(at: index + (providerHasDefault ? 1 : 0))
        } else {
            providerPopup.selectItem(at: 0)
        }
        providerPopup.isEnabled = !providers.isEmpty

        modelPopup.removeAllItems()
        modelPopup.addItem(withTitle: "Default")
        var modelIndex = 0
        for (index, descriptor) in models.enumerated() {
            modelPopup.addItem(withTitle: descriptor.title)
            if descriptor.id == model { modelIndex = index + 1 }
        }
        if let model, modelIndex == 0 {
            // A model the catalog doesn't list keeps showing by its ID.
            modelPopup.addItem(withTitle: model)
            self.models.append(AgentModelDescriptor(id: model, title: model, reasoningEfforts: []))
            modelIndex = self.models.count
        }
        modelPopup.selectItem(at: modelIndex)
        modelPopup.isEnabled = selected != nil

        effortPopup.removeAllItems()
        effortPopup.addItem(withTitle: "Default")
        var effortIndex = 0
        for (index, level) in efforts.enumerated() {
            effortPopup.addItem(withTitle: level.title)
            if level == effort { effortIndex = index + 1 }
        }
        if let effort, effortIndex == 0 {
            effortPopup.addItem(withTitle: effort.title)
            self.efforts.append(effort)
            effortIndex = self.efforts.count
        }
        effortPopup.selectItem(at: effortIndex)
        effortPopup.isEnabled = selected != nil && !self.efforts.isEmpty
    }

    @objc private func providerChanged() {
        let index = providerPopup.indexOfSelectedItem - (providerHasDefault ? 1 : 0)
        guard providers.indices.contains(index) else { return }
        onProvider?(providers[index])
    }

    @objc private func modelChanged() {
        let index = modelPopup.indexOfSelectedItem - 1
        onModel?(models.indices.contains(index) ? models[index].id : nil)
    }

    @objc private func effortChanged() {
        let index = effortPopup.indexOfSelectedItem - 1
        onEffort?(efforts.indices.contains(index) ? efforts[index] : nil)
    }
}
