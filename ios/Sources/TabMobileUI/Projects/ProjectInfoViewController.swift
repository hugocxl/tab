import TabCommon
import TabMobileKit
import TabProtocol
import UIKit
import UniformTypeIdentifiers

/// A project's info, as the desktop's Project panel shows it: its goal, the
/// memory and shared files its agents read, the models its coordinator and
/// threads run, and resetting, archiving or deleting it.
final class ProjectInfoViewController: UITableViewController, UIDocumentPickerDelegate {
    private enum Row: Hashable {
        case goal
        case mainMemory
        case note(ProjectFile)
        case addNote
        case file(ProjectFile)
        case addFile
        case repository(RepositoryId)
        case name, icon
        case provider(Role), model(Role), effort(Role)
        case coordinatorAutoReset
        case resetCoordinator, archive, delete
    }

    /// `ProjectAgentRole`, hashable for rows.
    private enum Role: Hashable {
        case coordinator, threads

        var agentRole: ProjectAgentRole { self == .coordinator ? .coordinator : .threads }
    }

    /// One choice of an action sheet: its title, whether it is the current one, and what picking it does.
    private typealias Option = (String, Bool, () -> Void)

    private struct Section: Equatable {
        var title: String?
        var footer: String?
        var rows: [Row]
    }

    private let server: ServerModel
    private let project: ProjectId
    private var sections: [Section] = []
    /// What the rows showed last, so an unchanged project doesn't reload the table.
    private var shownConfig: ProjectConfig?
    private var shownSnapshot: ProjectSnapshot?
    /// The server's providers, read once; nil until then.
    private var providers: [ProjectProviderChoice]?
    /// Each provider's models, by provider ID, once read.
    private var catalogs: [String: [AgentModelDescriptor]] = [:]
    private var loadingCatalogs: Set<String> = []

    init(server: ServerModel, project: ProjectId) {
        self.server = server
        self.project = project
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        if navigationController?.viewControllers.first === self {
            navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
                self?.dismiss(animated: true)
            })
        }
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        server.refreshProject(project)
        loadProviders()
    }

    private var config: ProjectConfig? { server.projectSnapshots[project]?.config ?? server.projects[project] }

    override func updateProperties() {
        super.updateProperties()
        let snapshot = server.projectSnapshots[project]
        let config = snapshot?.config ?? server.projects[project]
        title = config?.name ?? server.repository(project)?.name ?? "Project"
        guard let config else {
            var empty = UIContentUnavailableConfiguration.empty()
            empty.image = AppIcon.layers.systemImage
            empty.text = server.isConnected ? "Project Not Found" : "Not Connected"
            empty.secondaryText = server.isConnected ? "This project was deleted." : "Its Mac shows it once connected."
            contentUnavailableConfiguration = empty
            sections = []
            tableView.reloadData()
            return
        }
        contentUnavailableConfiguration = nil
        guard config != shownConfig || snapshot != shownSnapshot || sections.isEmpty else { return }
        shownConfig = config
        shownSnapshot = snapshot
        rebuild(config, snapshot: snapshot)
    }

    /// Rebuilds the rows from the project and its models, then the table.
    private func rebuild(_ config: ProjectConfig, snapshot: ProjectSnapshot?) {
        var next: [Section] = [Section(title: "Goal", rows: [.goal])]
        var memory: [Row] = [.mainMemory]
        memory += (snapshot?.memoryFiles ?? []).filter { $0.name != ProjectFile.mainMemory }.map(Row.note)
        memory.append(.addNote)
        next.append(Section(title: "Memory", footer: "Every agent in the project reads its memory and can add to it.", rows: memory))
        let files = (snapshot?.contextFiles ?? []).map(Row.file) + [.addFile]
        next.append(Section(title: "Shared Files", footer: snapshot.map { "\(ProjectFormat.bytes($0.totalBytes)) in all" }, rows: files))
        if !config.repositories.isEmpty {
            next.append(Section(title: "Linked Repositories", footer: "Linked repositories are changed on the Mac.",
                                rows: config.repositories.map { Row.repository($0.repository) }))
        }
        next.append(Section(title: "General", rows: [.name, .icon]))
        next.append(Section(title: "Coordinator",
                            footer: "Auto-reset saves active state to MEMORY.md and starts a fresh coordinator when context reaches the limit.",
                            rows: modelRows(.coordinator) + [.coordinatorAutoReset]))
        next.append(Section(title: "Threads",
                            footer: config.threadAuto && config.threadProvider == nil
                                ? "Threads pick a provider by the project's routing; set one to always use it." : nil,
                            rows: modelRows(.threads)))
        next.append(Section(title: "Coordinator & Danger Zone",
                            footer: "Resetting starts a fresh coordinator while keeping memory, files and thread history. "
                                + "Archived projects stay on the Mac and leave the Projects list.",
                            rows: [.resetCoordinator, .archive, .delete]))
        sections = next
        tableView.reloadData()
    }

    // MARK: Models

    /// The provider, model and effort `role` runs with.
    private func current(_ role: Role) -> (kind: AgentChatProvider?, id: String?, model: String?, effort: AgentReasoningEffort?) {
        guard let config else { return (nil, nil, nil, nil) }
        switch role {
        case .coordinator:
            return (config.coordinatorProvider, config.coordinatorProviderID, config.coordinatorModel, config.coordinatorEffort)
        case .threads:
            return (config.threadProvider, config.threadProviderID, config.threadModel, config.threadEffort)
        }
    }

    private func choice(_ role: Role) -> ProjectProviderChoice? {
        let value = current(role)
        return ProjectModelRules.selected(providers ?? [], kind: value.kind, id: value.id)
    }

    /// A provider row, then its model and effort once a provider is chosen and offers them.
    private func modelRows(_ role: Role) -> [Row] {
        guard let choice = choice(role) else { return [.provider(role)] }
        var rows: [Row] = [.provider(role), .model(role)]
        if !ProjectModelRules.efforts(catalogs[choice.id] ?? [], model: current(role).model).isEmpty { rows.append(.effort(role)) }
        loadCatalog(choice)
        return rows
    }

    private func loadProviders() {
        Task { [weak self] in
            guard let self, let state = try? await server.readAgentProviders() else { return }
            providers = ProjectModelRules.providers(state)
            if let config { rebuild(config, snapshot: server.projectSnapshots[project]) }
        }
    }

    private func loadCatalog(_ choice: ProjectProviderChoice) {
        guard catalogs[choice.id] == nil, !loadingCatalogs.contains(choice.id) else { return }
        loadingCatalogs.insert(choice.id)
        Task { [weak self] in
            guard let self else { return }
            let models = (try? await server.models(for: choice, in: project)) ?? []
            loadingCatalogs.remove(choice.id)
            catalogs[choice.id] = models
            if let config { rebuild(config, snapshot: server.projectSnapshots[project]) }
        }
    }

    private func modelTitle(_ model: String?, choice: ProjectProviderChoice?) -> String {
        guard let model else { return "Default" }
        return choice.flatMap { catalogs[$0.id]?.first { $0.id == model }?.title } ?? AgentModelName.title(model)
    }

    // MARK: Table

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].rows.count }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { sections[section].title }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? { sections[section].footer }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
        let row = sections[indexPath.section].rows[indexPath.row]
        var content = UIListContentConfiguration.valueCell()
        cell.accessoryType = .none
        cell.selectionStyle = .default
        switch row {
        case .goal:
            content = .cell()
            let goal = config?.description.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            content.text = goal.isEmpty ? "No goal yet" : goal
            content.textProperties.color = goal.isEmpty ? .secondaryLabel : .label
            content.textProperties.numberOfLines = 6
            cell.accessoryType = .disclosureIndicator
        case .mainMemory:
            content.text = ProjectFile.mainMemory
            content.image = FileIcon.image(for: ProjectFile.mainMemory, side: 20)
            let memory = server.projectSnapshots[project]?.memory ?? ""
            content.secondaryText = ProjectFormat.bytes(UInt64(memory.utf8.count))
            cell.accessoryType = .disclosureIndicator
        case .note(let file), .file(let file):
            content.text = file.name
            content.image = FileIcon.image(for: file.name, side: 20)
            content.secondaryText = ProjectFormat.bytes(file.size)
            cell.accessoryType = .disclosureIndicator
        case .addNote, .addFile:
            content = .cell()
            content.text = row == .addNote ? "Add Note…" : "Add File…"
            content.image = (row == .addNote ? AppIcon.filePlus : AppIcon.plus).systemImage
            content.textProperties.color = .tintColor
        case .repository(let id):
            content.text = server.repositoryName(id) ?? "Repository"
            content.image = AppIcon.folder.systemImage
            content.imageProperties.tintColor = AppIcon.folder.color()
            cell.selectionStyle = .none
        case .name:
            content.text = "Name"
            content.secondaryText = config?.name
        case .icon:
            let icon = ProjectIconCatalog.icon(for: config?.icon)
            content.text = "Icon"
            content.secondaryText = ProjectIconCatalog.choices.first { $0.icon == icon }?.label
            content.image = icon.systemImage
        case .provider(let role):
            content.text = "Agent"
            if let choice = choice(role) {
                content.secondaryText = choice.title
                content.image = AgentLogo.image(choice.kind, side: 20)
            } else if let kind = current(role).kind {
                content.secondaryText = kind.name
                content.image = AgentLogo.image(kind, side: 20)
            } else {
                content.secondaryText = role == .threads && config?.threadAuto == true ? "Automatic" : "Default"
            }
        case .model(let role):
            content.text = "Model"
            content.secondaryText = modelTitle(current(role).model, choice: choice(role))
        case .effort(let role):
            content.text = "Reasoning"
            content.secondaryText = current(role).effort?.title ?? "Default"
        case .coordinatorAutoReset:
            content.text = "Auto-reset"
            content.secondaryText = Self.autoResetTitle(config?.coordinatorAutoResetTokens)
        case .resetCoordinator:
            content = .cell()
            content.text = "Reset Coordinator"
            content.image = AppIcon.reset.systemImage
            content.textProperties.color = .tintColor
        case .archive:
            content = .cell()
            let archived = config?.archived == true
            content.text = archived ? "Unarchive Project" : "Archive Project"
            content.image = UIImage(systemName: archived ? "tray.and.arrow.up" : "archivebox")
            content.textProperties.color = .tintColor
        case .delete:
            content = .cell()
            content.text = "Delete Project"
            content.image = AppIcon.trash.systemImage
            content.textProperties.color = .systemRed
            content.imageProperties.tintColor = .systemRed
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        if case .repository = sections[indexPath.section].rows[indexPath.row] { return false }
        return true
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let row = sections[indexPath.section].rows[indexPath.row]
        let source = tableView.cellForRow(at: indexPath)
        switch row {
        case .goal: editGoal()
        case .mainMemory: editMainMemory()
        case .note(let file): open(file, editable: true)
        case .file(let file): open(file, editable: false)
        case .addNote: addNote()
        case .addFile: addFile()
        case .repository: break
        case .name: rename()
        case .icon: chooseIcon(from: source)
        case .provider(let role): chooseProvider(role, from: source)
        case .model(let role): chooseModel(role, from: source)
        case .effort(let role): chooseEffort(role, from: source)
        case .coordinatorAutoReset: chooseAutoReset(from: source)
        case .resetCoordinator: resetCoordinator()
        case .archive: toggleArchived()
        case .delete: deleteProject()
        }
    }

    override func tableView(_ tableView: UITableView,
                            trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let (file, kind) = removable(sections[indexPath.section].rows[indexPath.row]) else { return nil }
        let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
            self?.delete(file, kind: kind)
            done(false)
        }
        delete.image = AppIcon.trash.systemImage
        return UISwipeActionsConfiguration(actions: [delete])
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                            point: CGPoint) -> UIContextMenuConfiguration? {
        guard let (file, kind) = removable(sections[indexPath.section].rows[indexPath.row]) else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Open", image: AppIcon.fileText.systemImage) { _ in self?.open(file, editable: kind == .memory) },
                UIAction(title: "Delete", image: AppIcon.trash.systemImage, attributes: .destructive) { _ in
                    self?.delete(file, kind: kind)
                },
            ])
        })
    }

    private func removable(_ row: Row) -> (ProjectFile, ProjectFile.Kind)? {
        switch row {
        case .note(let file): (file, .memory)
        case .file(let file): (file, .contextFile)
        default: nil
        }
    }

    // MARK: Goal and memory

    private func editGoal() {
        let project = project
        let editor = ProjectTextEditorViewController(title: "Goal", text: config?.description ?? "", editable: true) { [server] _, text in
            try await server.projectRequest(.update(ProjectUpdate(project: project, description: text)))
        }
        navigationController?.pushViewController(editor, animated: true)
    }

    private func editMainMemory() {
        let project = project
        let text = server.projectSnapshots[project]?.memory ?? ""
        let editor = ProjectTextEditorViewController(title: ProjectFile.mainMemory, text: text, editable: true) { [server] _, text in
            try await server.projectRequest(.writeMemory(project: project, name: ProjectFile.mainMemory, content: text))
        }
        navigationController?.pushViewController(editor, animated: true)
    }

    private func addNote() {
        let project = project
        let editor = ProjectTextEditorViewController(title: "New Note", text: "", editable: true, nameField: true) { [server] name, text in
            try await server.projectRequest(.appendMemory(project: project, name: name ?? "note.md", content: text))
        }
        navigationController?.pushViewController(editor, animated: true)
    }

    /// Reads a memory note or shared file and shows it: notes to edit, shared text files to read.
    private func open(_ file: ProjectFile, editable: Bool) {
        let project = project
        let kind: ProjectFile.Kind = editable ? .memory : .contextFile
        Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await server.projectFile(project, kind: kind, name: file.name)
                guard let text = String(data: data, encoding: .utf8) else {
                    showProjectMessage(file.name, "This file can't be shown here.")
                    return
                }
                let editor = ProjectTextEditorViewController(title: file.name, text: text, editable: editable) { [server] _, text in
                    try await server.projectRequest(.writeMemory(project: project, name: file.name, content: text))
                }
                navigationController?.pushViewController(editor, animated: true)
            } catch {
                showProjectError("Couldn't Open “\(file.name)”", error)
            }
        }
    }

    private func delete(_ file: ProjectFile, kind: ProjectFile.Kind) {
        let message = kind == .memory ? "Agents no longer read this note." : "It's removed from the project for every agent."
        let project = project
        confirmProjectAction("Delete “\(file.name)”?", message: message, confirm: "Delete") { [weak self] in
            self?.send(.deleteFile(project: project, kind: kind, name: file.name), failing: "Couldn't Delete the File")
        }
    }

    // MARK: Shared files

    private func addFile() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            showProjectError("Couldn't Read the File", error)
            return
        }
        guard data.count <= Limits.maxFileBytes else {
            showProjectMessage("File Too Large", "Files over \(ProjectFormat.bytes(UInt64(Limits.maxFileBytes))) are added on the Mac.")
            return
        }
        send(.uploadContextFile(project: project, name: url.lastPathComponent, data: data), failing: "Couldn't Add the File")
    }

    // MARK: Settings

    private func rename() {
        let alert = UIAlertController(title: "Rename Project", message: nil, preferredStyle: .alert)
        alert.addTextField { [weak self] field in
            field.text = self?.config?.name
            field.placeholder = "Project name"
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Rename", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let name = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name != config?.name else { return }
            update([ProjectUpdate(project: project, name: name)], failing: "Couldn't Rename the Project")
        })
        present(alert, animated: true)
    }

    private func chooseIcon(from source: UIView?) {
        let current = ProjectIconCatalog.icon(for: config?.icon)
        choose("Icon", options: ProjectIconCatalog.choices.map { choice -> Option in
            (choice.label, choice.icon == current, { [weak self] in
                guard let self else { return }
                update([ProjectUpdate(project: project, icon: choice.icon.rawValue)], failing: "Couldn't Change the Icon")
            })
        }, from: source)
    }

    private func chooseProvider(_ role: Role, from source: UIView?) {
        guard let providers else {
            showProjectMessage("Loading Agents", "The Mac's agents are still loading. Try again in a moment.")
            return
        }
        let selected = choice(role)
        let project = project
        var options: [Option] = [
            (role == .threads && config?.threadAuto == true ? "Automatic" : "Default", selected == nil, { [weak self] in
                self?.update([ProjectModelRules.providerUpdate(project, role: role.agentRole, choice: nil)], failing: "Couldn't Change the Agent")
            }),
        ]
        for provider in providers {
            options.append((provider.title, provider == selected, { [weak self] in
                self?.update([ProjectModelRules.providerUpdate(project, role: role.agentRole, choice: provider)],
                             failing: "Couldn't Change the Agent")
            }))
        }
        choose(role == .coordinator ? "Coordinator Agent" : "Thread Agent", options: options, from: source)
    }

    private func chooseModel(_ role: Role, from source: UIView?) {
        guard let choice = choice(role) else { return }
        guard let models = catalogs[choice.id] else {
            showProjectMessage("Loading Models", "\(choice.title)'s models are still loading. Try again in a moment.")
            return
        }
        let model = current(role).model
        let project = project
        var options: [Option] = [
            ("Default", model == nil, { [weak self] in
                self?.update([ProjectModelRules.modelUpdate(project, role: role.agentRole, model: nil)], failing: "Couldn't Change the Model")
            }),
        ]
        for descriptor in models {
            options.append((descriptor.title, descriptor.id == model, { [weak self] in
                self?.update([ProjectModelRules.modelUpdate(project, role: role.agentRole, model: descriptor.id)],
                             failing: "Couldn't Change the Model")
            }))
        }
        choose("Model", options: options, from: source)
    }

    private func chooseEffort(_ role: Role, from source: UIView?) {
        guard let choice = choice(role) else { return }
        let value = current(role)
        let project = project
        let efforts = ProjectModelRules.efforts(catalogs[choice.id] ?? [], model: value.model)
        let options: [Option] = ([nil] + efforts.map(Optional.some)).map { effort -> Option in
            (effort?.title ?? "Default", effort == value.effort, { [weak self] in
                self?.update(ProjectModelRules.effortUpdates(project, role: role.agentRole, model: value.model, effort: effort),
                             failing: "Couldn't Change the Reasoning")
            })
        }
        choose("Reasoning", options: options, from: source)
    }

    private func chooseAutoReset(from source: UIView?) {
        let current = config?.coordinatorAutoResetTokens
        let project = project
        let presets = [150_000, 200_000, 300_000, 500_000]
        var values = presets
        if let current, !values.contains(current) { values.append(current); values.sort() }
        let choices: [Int?] = [nil] + values.map(Optional.some)
        let options: [Option] = choices.map { value in
            (Self.autoResetTitle(value), value == current, { [weak self] in
                let change = value.map { ProjectUpdate(project: project, coordinatorAutoResetTokens: $0) }
                    ?? ProjectUpdate(project: project, clearCoordinatorAutoResetTokens: true)
                self?.update([change], failing: "Couldn't Change Auto-Reset")
            })
        }
        choose("Auto-reset Coordinator", options: options, from: source)
    }

    private static func autoResetTitle(_ tokens: Int?) -> String {
        guard let tokens else { return "Off" }
        if tokens >= 1_000_000 {
            let millions = Double(tokens) / 1_000_000
            let number = millions.rounded() == millions ? "\(Int(millions))M" : String(format: "%.1fM", millions)
            return "\(number) tokens"
        }
        return "\((tokens + 500) / 1_000)k tokens"
    }

    /// An action sheet of `options`, the current one checked.
    private func choose(_ title: String, options: [Option], from source: UIView?) {
        let sheet = UIAlertController(title: title, message: nil, preferredStyle: .actionSheet)
        for (name, checked, action) in options {
            sheet.addAction(UIAlertAction(title: checked ? "✓ \(name)" : name, style: .default) { _ in action() })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.popoverPresentationController?.sourceView = source ?? view
        present(sheet, animated: true)
    }

    // MARK: Coordinator and danger zone

    private func resetCoordinator() {
        confirmProjectAction("Reset coordinator?",
                             message: "Starts a fresh coordinator session carrying a summary of the current one. "
                                 + "Memory, files and threads stay intact.",
                             confirm: "Reset Coordinator", destructive: false) { [weak self] in
            guard let self else { return }
            send(.resetCoordinator(project: project, carrySummary: true), failing: "Couldn't Reset the Coordinator")
        }
    }

    private func toggleArchived() {
        let archiving = config?.archived != true
        let project = project
        Task { [weak self] in
            guard let self else { return }
            do {
                try await server.projectRequest(.update(ProjectUpdate(project: project, archived: archiving)))
                // An archived project's card leaves the list this sheet came from.
                if archiving { dismiss(animated: true) }
            } catch {
                showProjectError(archiving ? "Couldn't Archive the Project" : "Couldn't Unarchive the Project", error)
            }
        }
    }

    private func deleteProject() {
        let name = config?.name ?? "this project"
        let project = project
        confirmProjectAction("Delete “\(name)”?",
                             message: "This stops its coordinator and threads and permanently deletes its memory and files. "
                                 + "This can't be undone.",
                             confirm: "Delete Project") { [weak self] in
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await server.projectRequest(.delete(project: project))
                    dismiss(animated: true)
                } catch {
                    showProjectError("Couldn't Delete the Project", error)
                }
            }
        }
    }

    // MARK: Sending

    /// Sends `updates` in order, as the protocol clears some values together.
    private func update(_ updates: [ProjectUpdate], failing what: String) {
        Task { [weak self] in
            guard let self else { return }
            do {
                for update in updates { try await server.projectRequest(.update(update)) }
            } catch {
                showProjectError(what, error)
            }
        }
    }

    private func send(_ request: ProjectRequest, failing what: String) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await server.projectRequest(request)
            } catch {
                showProjectError(what, error)
            }
        }
    }
}
