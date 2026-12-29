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

    /// The usage thresholds offered, with the project's own when it isn't one of them.
    static func thresholds(current: Int) -> [Int] {
        let presets = [70, 80, 90, 95, 100]
        return presets.contains(current) ? presets : (presets + [current]).sorted()
    }

    /// The coordinator auto-reset token limits offered, with the project's own when it isn't one of them.
    static func autoResetChoices(current: Int?) -> [Int?] {
        let presets = [150_000, 200_000, 300_000, 500_000]
        var values = presets
        if let current, !values.contains(current) { values.append(current); values.sort() }
        return [nil] + values.map(Optional.some)
    }

    static func autoResetTitle(_ tokens: Int?) -> String {
        guard let tokens else { return "Off" }
        if tokens >= 1_000_000 {
            let millions = Double(tokens) / 1_000_000
            let number = millions.rounded() == millions ? "\(Int(millions))M" : String(format: "%.1fM", millions)
            return "\(number) tokens"
        }
        return "\((tokens + 500) / 1_000)k tokens"
    }

    static func autoResetUpdate(_ project: ProjectId, tokens: Int?) -> ProjectUpdate {
        if let tokens {
            ProjectUpdate(project: project, coordinatorAutoResetTokens: tokens)
        } else {
            ProjectUpdate(project: project, clearCoordinatorAutoResetTokens: true)
        }
    }

    /// `routing` with providers skipped once their usage window is `threshold` percent full.
    static func routing(_ routing: ProjectModelRouting, threshold: Int) -> ProjectModelRouting {
        var routing = routing
        routing.softUsageThreshold = threshold
        return routing
    }

    /// `routing` with `profile` sent to `choice` first, or back to automatic picking with nil.
    static func routing(_ routing: ProjectModelRouting, profile: ProjectModelProfile,
                        choice: ProjectProviderChoice?) -> ProjectModelRouting {
        var routing = routing
        if let choice {
            routing.profiles[profile.rawValue] = [ProjectModelTarget(provider: choice.kind, providerID: choice.id)]
        } else {
            routing.profiles[profile.rawValue] = nil
        }
        return routing
    }

    /// The provider a profile goes to first, if the project names one.
    static func profileChoice(_ routing: ProjectModelRouting, profile: ProjectModelProfile,
                              choices: [ProjectProviderChoice]) -> ProjectProviderChoice? {
        guard let target = routing.profiles[profile.rawValue]?.first else { return nil }
        return selected(choices, kind: target.provider, id: target.providerID)
    }

    /// The change that picks `choice` for `role`, or clears the provider back to Default with nil.
    static func providerUpdate(_ project: ProjectId, role: ProjectAgentRole,
                               choice: ProjectProviderChoice?) -> ProjectUpdate {
        switch (role, choice) {
        case (.coordinator, let choice?):
            ProjectUpdate(project: project, coordinatorProvider: choice.kind, coordinatorProviderID: choice.id,
                          clearCoordinatorModel: true)
        case (.coordinator, nil):
            ProjectUpdate(project: project, clearCoordinatorProvider: true)
        case (.threads, let choice?):
            ProjectUpdate(project: project, threadProvider: choice.kind, threadProviderID: choice.id,
                          clearThreadModel: true)
        case (.threads, nil):
            ProjectUpdate(project: project, clearThreadProvider: true)
        }
    }

    /// The change that picks `model`, or returns to the default with nil.
    static func modelUpdate(_ project: ProjectId, role: ProjectAgentRole, model: String?) -> ProjectUpdate {
        switch (role, model) {
        case (.coordinator, let model?): ProjectUpdate(project: project, coordinatorModel: model)
        case (.coordinator, nil): ProjectUpdate(project: project, clearCoordinatorModel: true)
        case (.threads, let model?): ProjectUpdate(project: project, threadModel: model)
        case (.threads, nil): ProjectUpdate(project: project, clearThreadModel: true)
        }
    }

    /// The changes that pick `effort` with `model`. Returning to the default effort clears both
    /// and then sets the model again, since the protocol clears them together.
    static func effortUpdates(_ project: ProjectId, role: ProjectAgentRole, model: String?,
                              effort: AgentReasoningEffort?) -> [ProjectUpdate] {
        if let effort {
            switch role {
            case .coordinator: return [ProjectUpdate(project: project, coordinatorEffort: effort)]
            case .threads: return [ProjectUpdate(project: project, threadEffort: effort)]
            }
        }
        var updates = [modelUpdate(project, role: role, model: nil)]
        if let model { updates.append(modelUpdate(project, role: role, model: model)) }
        return updates
    }
}

/// The settings cards of a project's panel: its name, icon and purpose (General), the models its
/// coordinator and threads run (Models), and archiving or deleting it (Danger zone). The panel
/// that hosts them loads the project and hands each snapshot over with `show(_:)`.
@MainActor
final class ProjectSettingsSections: NSObject {
    private let model: AppModel
    private let callbacks: ProjectPanelCallbacks
    /// A change the sections made came back from the server.
    var onSnapshot: ((ProjectSnapshot) -> Void)?

    // General
    let generalCard = ProjectCardView()
    let nameField = NSTextField(string: "")
    private let iconGrid = ProjectIconGrid()
    private let hostValue = makeLabel("", font: AppFont.body)
    private let descriptionBox = ProjectTextBox(placeholder: "Describe the project in a few sentences.")
    private let descriptionStatus = makeLabel("", font: AppFont.footnote)
    private let descriptionSave = PillButton("Save", style: .plain)
    // Repositories
    let repositoriesCard = ProjectCardView()
    private let onlyLinkedCheck = NSButton(checkboxWithTitle: "Threads work only in these repositories",
                                           target: nil, action: nil)
    /// Keeps each row's field delegates alive while the rows show.
    private var linkDelegates: [ProjectFieldDelegate] = []
    /// The links as last shown, to tell when to rebuild the rows.
    private var shownLinks: [ProjectRepositoryLink]?
    // Models & routing
    let modelsCard = ProjectCardView()
    let coordinatorPopups = ProjectModelPopups()
    let autoResetPopup = NSPopUpButton()
    private var autoResetChoices: [Int?] = []
    let threadPopups = ProjectModelPopups()
    private let defaultProfilePopup = NSPopUpButton()
    private let rateLimitPopup = NSPopUpButton()
    let thresholdPopup = NSPopUpButton()
    private var thresholdChoices: [Int] = []
    private var thresholdGridRow: NSGridRow?
    private let profilesHeader = projectLabel("Profile overrides", font: AppFont.small, role: .muted, theme: AppTheme.shared)
    private let profilesGrid = NSGridView(numberOfColumns: 2, rows: 0)
    /// Each profile's popup and the providers it lists after Automatic.
    private(set) var profilePopups: [(profile: ProjectModelProfile, popup: NSPopUpButton)] = []
    private var profileChoices: [ProjectProviderChoice] = []
    /// The overrides as last shown, to leave an open menu alone while they stay the same.
    private struct ShownProfiles: Equatable {
        let choices: [ProjectProviderChoice]
        let selected: [ProjectProviderChoice?]
        let visible: Bool
    }
    private var shownProfiles: ShownProfiles?
    private let providerPoolHeader = projectLabel("Provider pool", font: AppFont.small, role: .muted, theme: AppTheme.shared)
    private let providerPoolStack = NSStackView()
    private var poolButtons: [(id: String, button: NSButton)] = []
    /// The pool as last shown, to leave the checkboxes alone while it stays the same.
    private struct ShownPool: Equatable {
        let choices: [ProjectProviderChoice]
        let allowed: [String]?
        let visible: Bool
    }
    private var shownPool: ShownPool?
    // Danger zone
    let dangerCard = ProjectCardView()
    private let resetCoordinatorButton = PillButton("Reset Coordinator")
    private let archiveButton = PillButton("Archive Project")
    private let deleteButton = PillButton("Delete Project…", style: .destructive)

    private(set) var target: ProjectPanelTarget?
    private(set) var snapshot: ProjectSnapshot?
    private var providers: AgentProvidersState?
    /// Each provider ID's models, as the server last listed them.
    private var catalogs: [String: [AgentModelDescriptor]] = [:]
    private var loadingCatalogs: Set<String> = []
    private var nameDirty = false
    private var descriptionDirty = false
    private let nameDelegate = ProjectFieldDelegate()

    init(model: AppModel, callbacks: ProjectPanelCallbacks) {
        self.model = model
        self.callbacks = callbacks
        super.init()
        let theme = model.theme
        for section in [generalCard, repositoriesCard, modelsCard, dangerCard] { section.theme = theme }
        buildGeneral()
        onlyLinkedCheck.controlSize = .small
        onlyLinkedCheck.font = AppFont.small
        onlyLinkedCheck.target = self
        onlyLinkedCheck.action = #selector(onlyLinkedToggled)
        buildModels()
        buildDanger()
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
        hostValue.identifier = NSUserInterfaceItemIdentifier(ProjectLabelRole.text.rawValue)
        hostValue.lineBreakMode = .byTruncatingTail
        let hostLabel = projectLabel("Host", font: AppFont.small, role: .muted, theme: model.theme)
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
        let title = projectLabel("What do you want to work on?", font: AppFont.small, role: .muted, theme: model.theme)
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

    private func buildModels() {
        let theme = model.theme
        modelsCard.add(projectCardHeader("Models & routing", theme: theme))

        coordinatorPopups.theme = theme
        coordinatorPopups.onProvider = { [weak self] choice in self?.chooseProvider(choice, role: .coordinator) }
        coordinatorPopups.onModel = { [weak self] model in self?.chooseModel(model, role: .coordinator) }
        coordinatorPopups.onEffort = { [weak self] effort in self?.chooseEffort(effort, role: .coordinator) }
        modelsCard.add(projectLabel("Coordinator", font: AppFont.bodyMedium, role: .text, theme: model.theme))
        modelsCard.add(coordinatorPopups)

        autoResetPopup.controlSize = .small
        autoResetPopup.font = AppFont.small
        autoResetPopup.target = self
        autoResetPopup.action = #selector(autoResetChanged)
        autoResetPopup.setAccessibilityLabel("Auto-reset context")
        autoResetPopup.toolTip = "Flush active state to MEMORY.md and start a fresh coordinator session once context reaches this many tokens."
        autoResetPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let coordinatorGrid = NSGridView(views: [
            [projectLabel("Auto-reset", font: AppFont.small, role: .muted, theme: model.theme), autoResetPopup],
        ])
        coordinatorGrid.columnSpacing = Metrics.gutter
        coordinatorGrid.column(at: 0).xPlacement = .leading
        coordinatorGrid.rowAlignment = .firstBaseline
        coordinatorGrid.translatesAutoresizingMaskIntoConstraints = false
        modelsCard.add(coordinatorGrid)

        for (popup, label, action) in [
            (defaultProfilePopup, "Default profile", #selector(defaultProfileChanged)),
            (rateLimitPopup, "Usage limits", #selector(rateLimitPolicyChanged)),
            (thresholdPopup, "Usage threshold", #selector(thresholdChanged)),
        ] {
            popup.controlSize = .small
            popup.font = AppFont.small
            popup.target = self
            popup.action = action
            popup.setAccessibilityLabel(label)
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for profile in ProjectModelProfile.allCases { defaultProfilePopup.addItem(withTitle: profile.title) }
        for policy in ProjectModelRouting.RateLimitPolicy.allCases { rateLimitPopup.addItem(withTitle: policy.title) }

        threadPopups.theme = theme
        threadPopups.onProvider = { [weak self] choice in self?.chooseProvider(choice, role: .threads) }
        threadPopups.onModel = { [weak self] model in self?.chooseModel(model, role: .threads) }
        threadPopups.onEffort = { [weak self] effort in self?.chooseEffort(effort, role: .threads) }
        threadPopups.onAuto = { [weak self] on in self?.chooseAuto(on) }
        modelsCard.add(projectLabel("Threads", font: AppFont.bodyMedium, role: .text, theme: model.theme))
        modelsCard.add(threadPopups)

        let routingGrid = NSGridView(views: [
            [projectLabel("Default profile", font: AppFont.small, role: .muted, theme: model.theme), defaultProfilePopup],
            [projectLabel("Usage limits", font: AppFont.small, role: .muted, theme: model.theme), rateLimitPopup],
            [projectLabel("Usage threshold", font: AppFont.small, role: .muted, theme: model.theme), thresholdPopup],
        ])
        thresholdPopup.toolTip = "Skip a provider once this much of its usage window is used, while another has room."
        routingGrid.rowSpacing = 6
        routingGrid.columnSpacing = Metrics.gutter
        routingGrid.column(at: 0).xPlacement = .leading
        routingGrid.rowAlignment = .firstBaseline
        routingGrid.translatesAutoresizingMaskIntoConstraints = false
        modelsCard.add(routingGrid)
        thresholdGridRow = routingGrid.row(at: 2)

        profilesHeader.textColor = theme.fgMuted
        profilesGrid.rowSpacing = 6
        profilesGrid.columnSpacing = Metrics.gutter
        profilesGrid.column(at: 0).xPlacement = .leading
        profilesGrid.rowAlignment = .firstBaseline
        profilesGrid.translatesAutoresizingMaskIntoConstraints = false
        for profile in ProjectModelProfile.allCases {
            let popup = NSPopUpButton()
            popup.controlSize = .small
            popup.font = AppFont.small
            popup.target = self
            popup.action = #selector(profileOverrideChanged(_:))
            popup.setAccessibilityLabel("\(profile.title) profile")
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            profilesGrid.addRow(with: [projectLabel(profile.title, font: AppFont.small, role: .muted, theme: model.theme), popup])
            profilePopups.append((profile, popup))
        }
        modelsCard.add(profilesHeader)
        modelsCard.add(profilesGrid)

        providerPoolHeader.textColor = theme.fgMuted
        providerPoolStack.orientation = .vertical
        providerPoolStack.alignment = .leading
        providerPoolStack.spacing = 4
        modelsCard.add(providerPoolHeader)
        modelsCard.add(providerPoolStack)
    }

    private func buildDanger() {
        let theme = model.theme
        dangerCard.add(projectCardHeader("Coordinator & danger zone", theme: theme))
        dangerCard.add(projectHint("Resetting starts a fresh coordinator while keeping memory, files and thread history.", theme: theme))
        resetCoordinatorButton.onPress = { [weak self] in self?.confirmResetCoordinator() }
        dangerCard.add(resetCoordinatorButton)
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
        let label = projectLabel(title, font: AppFont.small, role: .muted, theme: model.theme)
        let column = NSStackView(views: [label, control])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        control.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        return column
    }

    // MARK: Lifecycle

    /// Points the sections at another project, saving edits to the one before.
    func setTarget(_ next: ProjectPanelTarget?) {
        commitEdits()
        target = next
        snapshot = nil
        shownLinks = nil
        shownPool = nil
        shownProfiles = nil
        providers = nil
        catalogs = [:]
        loadingCatalogs = []
        nameDirty = false
        descriptionDirty = false
        descriptionBox.string = ""
    }

    /// Saves a name or description being edited.
    func commitEdits() {
        saveName()
        saveDescription()
    }

    /// Shows the project as `next` describes it.
    func show(_ next: ProjectSnapshot) {
        snapshot = next
        render()
    }

    /// Reads the providers the server runs, for the model popups.
    func loadProviders() async {
        guard let target, let client = model.sideClient(for: target.id) else { return }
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

    /// Loads `choice`'s models once, then renders again.
    private func loadCatalog(_ choice: ProjectProviderChoice) {
        guard let target, catalogs[choice.id] == nil, !loadingCatalogs.contains(choice.id),
              let client = model.sideClient(for: target.id) else { return }
        loadingCatalogs.insert(choice.id)
        Task { @MainActor [weak self] in
            let request = AgentModelCatalogRequest(repository: target.id, provider: choice.kind, providerID: choice.id)
            let models = (try? await client.agentModelCatalog(request))?.models ?? []
            guard let self, self.target == target else { return }
            self.loadingCatalogs.remove(choice.id)
            self.catalogs[choice.id] = models
            self.render()
        }
    }

    private func update(_ updates: [ProjectUpdate], failing what: String) {
        guard let target, let client = model.sideClient(for: target.id) else {
            toast("Not connected to the project's computer.")
            return
        }
        for update in updates {
            do {
                try update.validate()
            } catch {
                toast("\(what): that value isn't allowed.")
                restore()
                return
            }
        }
        Task { @MainActor [weak self] in
            do {
                var latest: ProjectSnapshot?
                for update in updates {
                    latest = try await client.projectSnapshot(.update(update))
                }
                guard let self, self.target == target, let latest else { return }
                self.onSnapshot?(latest)
            } catch {
                self?.toast("\(what): \(ProjectFormat.error(error))")
                self?.restore()
            }
        }
    }

    /// Shows the project's values again after a refused change, over what the person picked.
    private func restore() {
        coordinatorPopups.forgetShown()
        threadPopups.forgetShown()
        shownPool = nil
        shownProfiles = nil
        render()
    }

    private func toast(_ text: String) {
        model.presenter?.showToast(text, style: .error)
    }

    // MARK: Rendering

    private func render() {
        guard let target, let snapshot else { return }
        let config = snapshot.config
        if !nameDirty && nameField.window?.firstResponder !== nameField.currentEditor() { nameField.stringValue = config.name }
        iconGrid.selected = ProjectIconCatalog.icon(for: config.icon).rawValue
        hostValue.stringValue = model.projectHostName(for: target.serverId)
        if !descriptionDirty && !descriptionBox.isEditing { descriptionBox.string = config.description }
        updateDescriptionStatus()

        let choices = ProjectModelRules.providers(providers)
        renderPopups(coordinatorPopups, choices: choices, kind: config.coordinatorProvider,
                     id: config.coordinatorProviderID, model: config.coordinatorModel, effort: config.coordinatorEffort,
                     auto: nil)
        renderAutoReset(config.coordinatorAutoResetTokens)
        let isDynamic = config.threadAuto
        renderPopups(threadPopups, choices: choices, kind: config.threadProvider,
                     id: config.threadProviderID, model: config.threadModel, effort: config.threadEffort,
                     auto: isDynamic)
        if let profileIndex = ProjectModelProfile.allCases.firstIndex(of: config.routing.defaultProfile) {
            defaultProfilePopup.selectItem(at: profileIndex)
        }
        if let policyIndex = ProjectModelRouting.RateLimitPolicy.allCases.firstIndex(of: config.routing.rateLimitPolicy) {
            rateLimitPopup.selectItem(at: policyIndex)
        }
        renderRepositories(config)
        defaultProfilePopup.isEnabled = isDynamic
        let failsOver = config.routing.rateLimitPolicy == .failoverThenWait
        renderProviderPool(choices: choices, allowed: config.routing.allowedProviders,
                           visible: choices.count > 1 && (isDynamic || failsOver))
        renderThreshold(config.routing.softUsageThreshold, visible: isDynamic || failsOver)
        renderProfiles(config.routing, choices: choices, visible: isDynamic && !choices.isEmpty)
        archiveButton.title = config.archived ? "Unarchive Project" : "Archive Project"
    }

    /// The linked repositories: each with its folder, what it's for and the branch its lanes
    /// merge into, a button that links another, and whether threads stay inside them.
    private func renderRepositories(_ config: ProjectConfig) {
        onlyLinkedCheck.state = config.onlyLinkedRepositories ? .on : .off
        onlyLinkedCheck.isEnabled = !config.repositories.isEmpty
        // Rebuilding while a field edits would drop what is typed.
        guard shownLinks != config.repositories else { return }
        if let editing = repositoriesCard.window?.firstResponder as? NSView, editing.isDescendant(of: repositoriesCard) { return }
        shownLinks = config.repositories
        let theme = model.theme
        repositoriesCard.removeAll()
        linkDelegates = []
        let add = ChromeButton(.plus, label: "Link Repository", side: 22, glyph: 14) { [weak self] button in
            self?.showLinkMenu(from: button)
        }
        add.showsFill = false
        repositoriesCard.add(projectCardHeader("Repositories", theme: theme, trailing: [add]))
        repositoriesCard.add(projectHint(config.repositories.isEmpty
            ? "Link the repositories this project works in. Threads make their own worktrees of them; linking moves nothing."
            : "Threads make their own worktrees of these and merge into each one's base branch.", theme: theme))
        for (index, link) in config.repositories.enumerated() {
            repositoriesCard.add(linkRow(link, index: index))
        }
        repositoriesCard.add(onlyLinkedCheck)
    }

    private func linkRow(_ link: ProjectRepositoryLink, index: Int) -> NSView {
        let theme = model.theme
        let repository = model.state.repository(link.repository)
        let name = makeLabel(repository?.name ?? "Missing repository", font: AppFont.bodyMedium,
                             color: repository == nil ? theme.danger : theme.fg)
        let folder = projectLabel(repository?.directory.rawValue ?? "", font: AppFont.footnote, role: .muted, theme: model.theme)
        folder.lineBreakMode = .byTruncatingMiddle
        folder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let remove = ChromeButton(AppIcon.close, label: "Unlink \(repository?.name ?? "Repository")", side: 20, glyph: 12) { [weak self] _ in
            self?.unlink(index)
        }
        remove.showsFill = false
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let top = NSStackView(views: [name, spacer, remove])
        top.orientation = .horizontal
        top.alignment = .centerY

        func field(_ value: String?, placeholder: String, label: String, save: @escaping (String) -> Void) -> NSTextField {
            let field = NSTextField(string: value ?? "")
            field.font = AppFont.small
            field.controlSize = .small
            field.bezelStyle = .roundedBezel
            field.placeholderString = placeholder
            field.setAccessibilityLabel(label)
            let delegate = ProjectFieldDelegate()
            delegate.onEnd = { [weak field] in
                guard let field else { return }
                save(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            field.delegate = delegate
            linkDelegates.append(delegate)
            return field
        }
        let note = field(link.note, placeholder: "What it's for", label: "Note for \(repository?.name ?? "repository")") {
            [weak self] text in self?.editLink(index) { $0.note = text.isEmpty ? nil : text }
        }
        let base = field(link.baseBranch, placeholder: "Base branch: the one checked out",
                         label: "Base branch of \(repository?.name ?? "repository")") {
            [weak self] text in self?.editLink(index) { $0.baseBranch = text.isEmpty ? nil : text }
        }
        let column = NSStackView(views: [top, folder, note, base])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        for view in [top, folder, note, base] {
            view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        return column
    }

    /// The repositories of the project's computer it may link: not Home, projects, worktrees
    /// or those it links already.
    private func showLinkMenu(from button: NSView) {
        guard let target, let snapshot else { return }
        let linked = Set(snapshot.config.repositories.map(\.repository))
        let candidates = model.state.repositories.filter {
            $0.serverId == target.serverId && !$0.home && !$0.isProject && $0.kind != .worktree && !linked.contains($0.id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let menu = NSMenu()
        if candidates.isEmpty {
            let item = NSMenuItem(title: "No other repositories on this computer", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        for repository in candidates {
            let item = ActionMenuItem(repository.name) { [weak self] in self?.link(repository.id) }
            item.toolTip = repository.directory.rawValue
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    private func link(_ repository: RepositoryId) {
        guard let target, let snapshot else { return }
        let links = snapshot.config.repositories + [ProjectRepositoryLink(repository: repository)]
        update([ProjectUpdate(project: target.id, repositories: links)], failing: "Couldn't link the repository")
    }

    private func unlink(_ index: Int) {
        guard let target, let snapshot, snapshot.config.repositories.indices.contains(index) else { return }
        var links = snapshot.config.repositories
        links.remove(at: index)
        update([ProjectUpdate(project: target.id, repositories: links,
                              onlyLinkedRepositories: links.isEmpty ? false : nil)],
               failing: "Couldn't unlink the repository")
    }

    private func editLink(_ index: Int, _ edit: (inout ProjectRepositoryLink) -> Void) {
        guard let target, let snapshot, snapshot.config.repositories.indices.contains(index) else { return }
        var links = snapshot.config.repositories
        let before = links[index]
        edit(&links[index])
        guard links[index] != before else { return }
        shownLinks = links
        update([ProjectUpdate(project: target.id, repositories: links)], failing: "Couldn't change the repository")
    }

    @objc private func onlyLinkedToggled() {
        guard let target else { return }
        update([ProjectUpdate(project: target.id, onlyLinkedRepositories: onlyLinkedCheck.state == .on)],
               failing: "Couldn't change where threads work")
    }

    private func renderProviderPool(choices: [ProjectProviderChoice], allowed: [String]?, visible: Bool) {
        let shown = ShownPool(choices: choices, allowed: allowed, visible: visible)
        guard shown != shownPool else { return }
        shownPool = shown
        providerPoolHeader.isHidden = !visible
        providerPoolStack.isHidden = !visible
        for subview in providerPoolStack.arrangedSubviews {
            providerPoolStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        poolButtons = []
        guard visible else { return }
        let selectedSet = allowed.map(Set.init)
        for choice in choices {
            let check = NSButton(checkboxWithTitle: choice.title, target: self, action: #selector(providerPoolToggled(_:)))
            check.controlSize = .small
            check.font = AppFont.small
            check.state = selectedSet.map { $0.contains(choice.id) ? .on : .off } ?? .on
            providerPoolStack.addArrangedSubview(check)
            poolButtons.append((choice.id, check))
        }
    }

    private func renderAutoReset(_ tokens: Int?) {
        let choices = ProjectModelRules.autoResetChoices(current: tokens)
        if choices != autoResetChoices {
            autoResetChoices = choices
            autoResetPopup.removeAllItems()
            for value in choices { autoResetPopup.addItem(withTitle: ProjectModelRules.autoResetTitle(value)) }
        }
        if let index = choices.firstIndex(of: tokens), autoResetPopup.indexOfSelectedItem != index {
            autoResetPopup.selectItem(at: index)
        }
    }

    private func renderThreshold(_ threshold: Int, visible: Bool) {
        thresholdGridRow?.isHidden = !visible
        let choices = ProjectModelRules.thresholds(current: threshold)
        if choices != thresholdChoices {
            thresholdChoices = choices
            thresholdPopup.removeAllItems()
            for value in choices { thresholdPopup.addItem(withTitle: "\(value)%") }
        }
        if let index = choices.firstIndex(of: threshold), thresholdPopup.indexOfSelectedItem != index {
            thresholdPopup.selectItem(at: index)
        }
    }

    /// One popup per profile: Automatic, or a provider from the pool it goes to first.
    private func renderProfiles(_ routing: ProjectModelRouting, choices: [ProjectProviderChoice], visible: Bool) {
        let pool = routing.allowedProviders.map { allowed in choices.filter { allowed.contains($0.id) } } ?? choices
        let selected = ProjectModelProfile.allCases.map {
            ProjectModelRules.profileChoice(routing, profile: $0, choices: choices)
        }
        let shown = ShownProfiles(choices: pool, selected: selected, visible: visible)
        guard shown != shownProfiles else { return }
        shownProfiles = shown
        profilesHeader.isHidden = !visible
        profilesGrid.isHidden = !visible
        // A provider left out of the pool still shows while a profile names it.
        var listed = pool
        for choice in selected.compactMap(\.self) where !listed.contains(choice) { listed.append(choice) }
        profileChoices = listed
        for (index, entry) in profilePopups.enumerated() {
            entry.popup.removeAllItems()
            entry.popup.addItem(withTitle: "Automatic")
            for choice in listed { entry.popup.addItem(withTitle: choice.title) }
            let position = selected[index].flatMap { listed.firstIndex(of: $0) }
            entry.popup.selectItem(at: position.map { $0 + 1 } ?? 0)
        }
    }

    private func renderPopups(_ popups: ProjectModelPopups, choices: [ProjectProviderChoice], kind: AgentChatProvider?,
                              id: String?, model selectedModel: String?, effort: AgentReasoningEffort?, auto: Bool?) {
        var shown = choices
        let selected = ProjectModelRules.selected(choices, kind: kind, id: id)
        // A provider the server no longer lists still shows what the project uses.
        if selected == nil, let kind {
            shown.append(ProjectProviderChoice(id: id ?? kind.rawValue, kind: kind, title: id ?? kind.name))
        }
        let current = selected ?? kind.map { kind in shown.first { $0.kind == kind } } ?? nil
        let models = current.flatMap { catalogs[$0.id] } ?? []
        if let current, auto != true { loadCatalog(current) }
        popups.update(providers: shown, selected: current, models: models, model: selectedModel,
                      efforts: ProjectModelRules.efforts(models, model: selectedModel), effort: effort, auto: auto)
    }

    private func updateDescriptionStatus() {
        let count = descriptionBox.string.utf8.count
        let limit = ProjectConfig.maxDescription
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
        update([ProjectUpdate(project: target.id, name: name)], failing: "Couldn't rename the project")
    }

    private func saveIcon(_ id: String) {
        guard let target, snapshot?.config.icon != id else { return }
        update([ProjectUpdate(project: target.id, icon: id)], failing: "Couldn't change the icon")
    }

    private func saveDescription() {
        guard descriptionDirty, let target, snapshot != nil else { return }
        let text = descriptionBox.string
        guard text.utf8.count <= ProjectConfig.maxDescription else {
            toast("The description is too long to save.")
            return
        }
        descriptionDirty = false
        updateDescriptionStatus()
        update([ProjectUpdate(project: target.id, description: text)], failing: "Couldn't save the description")
    }

    private func chooseProvider(_ choice: ProjectProviderChoice?, role: ProjectAgentRole) {
        guard let target else { return }
        var change = ProjectModelRules.providerUpdate(target.id, role: role, choice: choice)
        if role == .threads, var routing = snapshot?.config.routing, routing.mode != .fixed {
            routing.mode = .fixed
            change.routing = routing
        }
        update([change], failing: "Couldn't change the provider")
    }

    private func chooseAuto(_ on: Bool) {
        guard let target, var routing = snapshot?.config.routing, (routing.mode == .dynamic) != on else { return }
        routing.mode = on ? .dynamic : .fixed
        update([ProjectUpdate(project: target.id, routing: routing)], failing: on ? "Couldn't turn on Auto" : "Couldn't turn off Auto")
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

    @objc private func defaultProfileChanged() {
        guard let target, var routing = snapshot?.config.routing else { return }
        let index = defaultProfilePopup.indexOfSelectedItem
        guard ProjectModelProfile.allCases.indices.contains(index) else { return }
        routing.defaultProfile = ProjectModelProfile.allCases[index]
        update([ProjectUpdate(project: target.id, routing: routing)], failing: "Couldn't change default profile")
    }

    @objc private func rateLimitPolicyChanged() {
        guard let target, var routing = snapshot?.config.routing else { return }
        let index = rateLimitPopup.indexOfSelectedItem
        guard ProjectModelRouting.RateLimitPolicy.allCases.indices.contains(index) else { return }
        routing.rateLimitPolicy = ProjectModelRouting.RateLimitPolicy.allCases[index]
        update([ProjectUpdate(project: target.id, routing: routing)], failing: "Couldn't change usage-limit policy")
    }

    @objc private func autoResetChanged() {
        guard let target, let current = snapshot?.config else { return }
        let index = autoResetPopup.indexOfSelectedItem
        guard autoResetChoices.indices.contains(index), autoResetChoices[index] != current.coordinatorAutoResetTokens else { return }
        update([ProjectModelRules.autoResetUpdate(target.id, tokens: autoResetChoices[index])],
               failing: "Couldn't change coordinator auto-reset")
    }

    @objc private func thresholdChanged() {
        guard let target, let routing = snapshot?.config.routing else { return }
        let index = thresholdPopup.indexOfSelectedItem
        guard thresholdChoices.indices.contains(index), thresholdChoices[index] != routing.softUsageThreshold else { return }
        update([ProjectUpdate(project: target.id, routing: ProjectModelRules.routing(routing, threshold: thresholdChoices[index]))],
               failing: "Couldn't change the usage threshold")
    }

    @objc private func profileOverrideChanged(_ sender: NSPopUpButton) {
        guard let target, let routing = snapshot?.config.routing,
              let profile = profilePopups.first(where: { $0.popup === sender })?.profile else { return }
        let index = sender.indexOfSelectedItem - 1
        let choice = profileChoices.indices.contains(index) ? profileChoices[index] : nil
        let next = ProjectModelRules.routing(routing, profile: profile, choice: choice)
        guard next != routing else { return }
        update([ProjectUpdate(project: target.id, routing: next)], failing: "Couldn't change the \(profile.title) profile")
    }

    @objc private func providerPoolToggled(_ sender: NSButton) {
        guard let target, var routing = snapshot?.config.routing else { return }
        let checked = poolButtons.filter { $0.button.state == .on }.map(\.id)
        if checked.isEmpty {
            sender.state = .on
            toast("Keep at least one provider in the pool.")
            return
        }
        routing.allowedProviders = checked.count == poolButtons.count ? nil : checked
        update([ProjectUpdate(project: target.id, routing: routing)], failing: "Couldn't update the provider pool")
    }

    private func confirmResetCoordinator() {
        guard let target else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let confirmed = await self.model.presenter?.confirm(
                title: "Reset coordinator?",
                message: "Starts a fresh coordinator session carrying a summary of the current one. Memory, files and threads stay intact.",
                confirm: "Reset Coordinator", destructive: false) ?? true
            guard confirmed else { return }
            switch await self.model.resetProjectCoordinator(target.id, carrySummary: true) {
            case .success(let snapshot):
                self.onSnapshot?(snapshot)
            case .failure(let error):
                self.toast("Couldn't reset the coordinator: \(error.message)")
            }
        }
    }

    private func toggleArchived() {
        guard let target, let config = snapshot?.config else { return }
        update([ProjectUpdate(project: target.id, archived: !config.archived)],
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
    var onProvider: ((ProjectProviderChoice?) -> Void)?
    var onModel: ((String?) -> Void)?
    var onEffort: ((AgentReasoningEffort?) -> Void)?
    /// Auto was turned on (the coordinator picks each thread's provider, model and effort), or off
    /// by choosing Default.
    var onAuto: ((Bool) -> Void)?

    let providerPopup = NSPopUpButton()
    let modelPopup = NSPopUpButton()
    let effortPopup = NSPopUpButton()
    private var providers: [ProjectProviderChoice] = []
    private var providerHasAuto = false
    private var models: [AgentModelDescriptor] = []
    private var efforts: [AgentReasoningEffort] = []

    /// What `update` last listed.
    private struct Shown: Equatable {
        let providers: [ProjectProviderChoice]
        let selected: ProjectProviderChoice?
        let models: [AgentModelDescriptor]
        let model: String?
        let efforts: [AgentReasoningEffort]
        let effort: AgentReasoningEffort?
        let auto: Bool?
    }
    private var shown: Shown?

    /// Makes the next `update` list the choices again, to put back a choice the server refused.
    func forgetShown() { shown = nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        let grid = NSGridView(views: [
            [projectLabel("Provider", font: AppFont.small, role: .muted, theme: theme), providerPopup],
            [projectLabel("Model", font: AppFont.small, role: .muted, theme: theme), modelPopup],
            [projectLabel("Effort", font: AppFont.small, role: .muted, theme: theme), effortPopup],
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

    /// The provider popup's first choice when `auto` is given.
    static let autoTitle = "Auto"

    /// Lists the choices with the current ones selected. Default clears back to the server default.
    /// A non-nil `auto` offers Auto first, and while it is on, the model and effort read as chosen per task.
    func update(providers: [ProjectProviderChoice], selected: ProjectProviderChoice?, models: [AgentModelDescriptor],
                model: String?, efforts: [AgentReasoningEffort], effort: AgentReasoningEffort?, auto: Bool? = nil) {
        // Rebuilding the menus while one is open drops the choice being made, so the same
        // choices leave them alone.
        let shown = Shown(providers: providers, selected: selected, models: models, model: model,
                          efforts: efforts, effort: effort, auto: auto)
        guard shown != self.shown else { return }
        self.shown = shown
        self.providers = providers
        self.models = models
        self.efforts = efforts
        providerHasAuto = auto != nil
        let lead = (providerHasAuto ? 1 : 0) + 1
        providerPopup.removeAllItems()
        if providerHasAuto {
            providerPopup.addItem(withTitle: Self.autoTitle)
            providerPopup.lastItem?.toolTip = "The server and coordinator pick a provider, model and effort for each task."
        }
        providerPopup.addItem(withTitle: "Default")
        for choice in providers { providerPopup.addItem(withTitle: choice.title) }
        if auto == true {
            providerPopup.selectItem(at: 0)
        } else if let selected, let index = providers.firstIndex(of: selected) {
            providerPopup.selectItem(at: index + lead)
        } else {
            providerPopup.selectItem(at: providerHasAuto ? 1 : 0)
        }
        providerPopup.isEnabled = !providers.isEmpty || providerHasAuto
        if auto == true {
            for popup in [modelPopup, effortPopup] {
                popup.removeAllItems()
                popup.addItem(withTitle: "Per task")
                popup.isEnabled = false
            }
            return
        }

        modelPopup.removeAllItems()
        modelPopup.addItem(withTitle: "Default")
        var modelIndex = 0
        for (index, descriptor) in models.enumerated() {
            modelPopup.addItem(withTitle: descriptor.title)
            if descriptor.id == model { modelIndex = index + 1 }
        }
        if let model, modelIndex == 0 {
            // A model the catalog doesn't list keeps showing by its ID.
            modelPopup.addItem(withTitle: AgentModelName.title(model))
            self.models.append(AgentModelDescriptor(id: model, title: AgentModelName.title(model), reasoningEfforts: []))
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
        if providerHasAuto && providerPopup.indexOfSelectedItem == 0 {
            onAuto?(true)
            return
        }
        let defaultIndex = providerHasAuto ? 1 : 0
        if providerPopup.indexOfSelectedItem == defaultIndex {
            // Choosing a provider for threads turns Auto off in the same change.
            onProvider?(nil)
            return
        }
        let index = providerPopup.indexOfSelectedItem - (defaultIndex + 1)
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
