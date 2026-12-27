import AppKit
import Combine
import TabClient
import TabCore
import TabProtocol
import UniformTypeIdentifiers

/// What the Context panel's inline editor shows.
enum ProjectContextDocument: Equatable {
    /// `MEMORY.md`.
    case mainMemory
    /// A note in `memory/`.
    case memory(String)
    /// A shared file in `files/`, read only.
    case contextFile(String)

    var name: String {
        switch self {
        case .mainMemory: ProjectFile.mainMemory
        case .memory(let name), .contextFile(let name): name
        }
    }

    var isEditable: Bool {
        if case .contextFile = self { return false }
        return true
    }
}

/// Helpers for the Context panel, kept apart from the views so they can be tested.
enum ProjectContextRules {
    /// The note name for what the person typed: trimmed, with `.md` added when it has no extension.
    /// Nil when it can't name a file.
    static func memoryName(_ typed: String) -> String? {
        var name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if (name as NSString).pathExtension.isEmpty { name += ".md" }
        guard name != ProjectFile.mainMemory else { return nil }
        do {
            try ProjectFile.validateName(name)
        } catch {
            return nil
        }
        return name
    }

    /// The first line with text in `memory`, for the `MEMORY.md` row.
    static func preview(_ memory: String) -> String {
        for line in memory.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "#>-* "))
            if !trimmed.isEmpty { return trimmed }
        }
        return "Empty"
    }

    /// The text of `data` when it reads as text: UTF-8 without NUL bytes.
    static func text(_ data: Data) -> String? {
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    /// The footer title: `Project`, or `Project · 42 KB` once its context holds something.
    static func footerTitle(_ snapshot: ProjectSnapshot?) -> String {
        guard let snapshot, snapshot.totalBytes > 0 else { return "Project" }
        return "Project · \(ProjectFormat.bytes(snapshot.totalBytes))"
    }
}

/// The Project tab of a project, one scrolling column of cards: General, then the context agents
/// share (instructions, memory and files, with memory and text files opening in an editor inside
/// the panel), then Models and the Danger zone.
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
    private var uploadButton: ChromeButton?
    private let message = NativeMessageView()
    private let overview = ScrollView()
    private var scrollFade: ScrollEdgeFade?
    private let overviewStack = NSStackView()
    private let editor = ProjectContextEditor()
    /// General, Models and the Danger zone.
    let settings: ProjectSettingsSections

    // Instructions
    private let instructionsCard = ProjectCardView()
    private let instructionsBox = ProjectTextBox(placeholder: "Tell agents how to work in this project.")
    private let instructionsStatus = makeLabel("", font: AppFont.footnote)
    private let instructionsSave = PillButton("Save", style: .plain)
    // Memory
    private let memoryCard = ProjectCardView()
    private var memoryNameField: InlineNameField?
    // Files
    private let filesCard = ProjectCardView()
    private let dropZone = ProjectDropZone()

    private lazy var reloader = ProjectReloadCoalescer { [weak self] in await self?.load() }
    private var changes: AnyCancellable?

    private(set) var target: ProjectPanelTarget?
    private(set) var snapshot: ProjectSnapshot?
    /// The model's copy of the project when the panel last looked at it.
    private var modelSnapshot: ProjectSnapshot?
    private(set) var document: ProjectContextDocument?
    private var failure: String?
    private var visible = false
    /// Instructions the person typed and hasn't saved; reloads leave them alone.
    private var instructionsDirty = false
    private var savingInstructions = false

    init(model: AppModel, callbacks: ProjectPanelCallbacks) {
        self.model = model
        self.callbacks = callbacks
        settings = ProjectSettingsSections(model: model, callbacks: callbacks)
        view = card
        build()
        currentRepositoryDidChange(model.currentRepository)
    }

    private func build() {
        let theme = model.theme
        card.theme = theme
        card.drawsCard = false
        card.setAccessibilityLabel("Project")
        footer.theme = theme
        footer.title = "Project"
        uploadButton = footer.addButton(.plus, label: "Upload Files") { [weak self] in self?.chooseFiles() }
        refreshButton = footer.addButton(.refresh, label: "Refresh") { [weak self] in self?.reload() }
        spinner.isHidden = true
        footer.setSpinner(spinner)
        message.theme = theme
        message.isHidden = true

        overviewStack.orientation = .vertical
        overviewStack.alignment = .leading
        overviewStack.spacing = 0
        overviewStack.edgeInsets = NSEdgeInsets(top: 0, left: RightSidebarFooter.innerInset, bottom: Metrics.gutter,
                                                right: RightSidebarFooter.outerInset)
        overviewStack.translatesAutoresizingMaskIntoConstraints = false
        overview.content.addSubview(overviewStack)
        overviewStack.pinEdges(to: overview.content)
        settings.onSnapshot = { [weak self] next in self?.apply(next) }
        for section in [settings.generalCard, settings.repositoriesCard, instructionsCard, memoryCard, filesCard,
                        settings.modelsCard, settings.dangerCard] {
            section.theme = theme
            overviewStack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: overviewStack.widthAnchor,
                                           constant: -(overviewStack.edgeInsets.left + overviewStack.edgeInsets.right)).isActive = true
        }
        buildInstructions()

        dropZone.theme = theme
        dropZone.onDrop = { [weak self] urls in self?.upload(urls) }
        editor.theme = theme
        editor.isHidden = true
        editor.onBack = { [weak self] in self?.closeDocument() }
        editor.onSave = { [weak self] text in self?.saveDocument(text) }
        editor.onDelete = { [weak self] in self?.deleteDocument() }

        for subview in [overview, editor, message, footer] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(subview)
        }
        for subview in [overview, editor, message] as [NSView] {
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
        scrollFade = ScrollEdgeFade(overview)
        card.onColorsChange = { [weak self] in self?.render() }
        render()
    }

    private func buildInstructions() {
        let theme = model.theme
        instructionsStatus.textColor = theme.fgMuted
        instructionsSave.controlSize = .small
        instructionsSave.isHidden = true
        instructionsSave.onPress = { [weak self] in self?.saveInstructions() }
        instructionsBox.theme = theme
        instructionsBox.onChange = { [weak self] _ in
            self?.instructionsDirty = true
            self?.updateInstructionsStatus()
        }
        instructionsBox.textView.onSave = { [weak self] in self?.saveInstructions() }
        instructionsBox.textView.onEndEditing = { [weak self] in self?.saveInstructions() }
        instructionsBox.heightAnchor.constraint(equalToConstant: 120).isActive = true
        instructionsCard.add(projectCardHeader("Instructions", theme: theme, trailing: [instructionsStatus, instructionsSave]))
        instructionsCard.add(instructionsBox)
    }

    // MARK: RightPanelContent

    func currentRepositoryDidChange(_ project: Repository?) {
        let next = ProjectPanelTarget(project)
        guard next != target else { return }
        if instructionsDirty { saveInstructions() }
        target = next
        settings.setTarget(next)
        snapshot = nil
        modelSnapshot = nil
        failure = nil
        document = nil
        instructionsDirty = false
        instructionsBox.string = ""
        if let next, let cached = model.projectSnapshot(for: next.id) {
            snapshot = cached
            modelSnapshot = cached
        }
        render()
        if visible { reload() }
    }

    func didShow() {
        if let current = ProjectPanelTarget(model.currentRepository), current != target {
            currentRepositoryDidChange(model.currentRepository)
        }
        visible = true
        changes = model.changes.sink { [weak self] changes in
            guard let self, changes.contains(.state) else { return }
            if ProjectPanelTarget(self.model.currentRepository) != self.target {
                self.currentRepositoryDidChange(self.model.currentRepository)
            } else {
                self.adoptModelSnapshot()
            }
        }
        adoptModelSnapshot()
        reload()
    }

    /// Shows the model's copy of the project when it changed since the panel last looked. The
    /// server reports every project change and the model reads it again, so the panel follows
    /// that copy instead of reading on each model change: a read here updates the model, which
    /// would ask for another read without end.
    private func adoptModelSnapshot() {
        guard let target, let cached = model.projectSnapshot(for: target.id), cached != modelSnapshot else { return }
        modelSnapshot = cached
        guard cached != snapshot else { return }
        snapshot = cached
        failure = nil
        render()
    }

    func didHide() {
        visible = false
        changes = nil
        if instructionsDirty { saveInstructions() }
        settings.commitEdits()
    }

    func focusContent() {
        if document != nil {
            editor.focus()
        } else {
            view.window?.makeFirstResponder(instructionsBox.textView)
        }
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
        await settings.loadProviders()
    }

    /// Shows `next` and tells the window.
    private func apply(_ next: ProjectSnapshot) {
        guard let target else { return }
        snapshot = next
        failure = nil
        // Only news reaches the window: each update redraws the sidebar and every panel.
        if model.projectSnapshot(for: target.id) != next { callbacks.onSnapshotUpdated(target.id, next) }
        render()
    }

    private func setBusy(_ busy: Bool) {
        spinner.isHidden = !busy
        refreshButton?.isHidden = busy
    }

    /// Runs `request` on the project's side connection and shows the snapshot it replies with.
    private func mutate(_ request: ProjectRequest, failing what: String,
                        then: (@MainActor () -> Void)? = nil) {
        guard let target, let client = model.sideClient(for: target.id) else {
            toast("Not connected to the project's computer.")
            return
        }
        do {
            try request.validate()
        } catch {
            toast("\(what): the name or text isn't allowed.")
            return
        }
        Task { @MainActor [weak self] in
            do {
                let next = try await client.projectSnapshot(request)
                guard let self, self.target == target else { return }
                self.apply(next)
                then?()
            } catch {
                self?.toast("\(what): \(ProjectFormat.error(error))")
            }
        }
    }

    private func toast(_ text: String) {
        model.presenter?.showToast(text, style: .error)
    }

    // MARK: Rendering

    var messageText: String { message.isHidden ? "" : message.text }
    var showsEditor: Bool { !editor.isHidden }

    private func render() {
        footer.title = ProjectContextRules.footerTitle(snapshot)
        uploadButton?.isEnabled = snapshot != nil
        guard target != nil else {
            showOnly(message)
            message.setPlaceholder("No project open", detail: "Open a project to see its settings.", icon: .settings)
            return
        }
        guard let snapshot else {
            showOnly(message)
            message.set(failure ?? "Loading…")
            return
        }
        if document != nil {
            showOnly(editor)
            return
        }
        showOnly(overview)
        if !instructionsDirty && !instructionsBox.isEditing { instructionsBox.string = snapshot.config.instructions }
        updateInstructionsStatus()
        renderMemory(snapshot)
        renderFiles(snapshot)
        settings.show(snapshot)
    }

    private func showOnly(_ view: NSView) {
        for candidate in [overview, editor, message] as [NSView] { candidate.isHidden = candidate !== view }
    }

    private func updateInstructionsStatus() {
        let count = instructionsBox.string.utf8.count
        let limit = ProjectConfig.maxInstructions
        let counter = ProjectFormat.count(count, of: limit)
        if savingInstructions {
            instructionsStatus.stringValue = "Saving…"
        } else {
            instructionsStatus.stringValue = instructionsDirty ? "Edited · \(counter)" : counter
        }
        instructionsStatus.textColor = count > limit ? model.theme.danger : model.theme.fgMuted
        instructionsSave.isHidden = !instructionsDirty || savingInstructions
    }

    private func renderMemory(_ snapshot: ProjectSnapshot) {
        let theme = model.theme
        memoryCard.removeAll()
        let add = ChromeButton(.plus, label: "New Note", side: 22, glyph: 14) { [weak self] _ in self?.beginNewNote() }
        add.showsFill = false
        memoryCard.add(projectCardHeader("Memory", theme: theme, trailing: [add]))
        memoryCard.add(projectHint("Notes agents read in every thread.", theme: theme))
        if let field = memoryNameField { memoryCard.add(field) }
        let mainSize = UInt64(snapshot.memory.utf8.count)
        let inlineLimit = UInt64(AgentContext.maxInlineMemoryBytes)
        let warningLimit = UInt64(AgentContext.memoryWarningBytes)
        let mainDetail: String
        if mainSize > inlineLimit {
            mainDetail = "\(ProjectFormat.bytes(mainSize)) · truncated in prompts at \(ProjectFormat.bytes(inlineLimit))"
        } else if mainSize >= warningLimit {
            mainDetail = "\(ProjectFormat.bytes(mainSize)) / \(ProjectFormat.bytes(inlineLimit)) inlined"
        } else {
            mainDetail = "\(ProjectContextRules.preview(snapshot.memory)) · \(ProjectFormat.bytes(mainSize))"
        }
        let main = ProjectFileRow(title: ProjectFile.mainMemory, detail: mainDetail,
                                  icon: AppIcon.markdown.image(size: 14, theme: theme), theme: theme)
        main.onClick = { [weak self] in self?.open(.mainMemory) }
        memoryCard.add(main)
        if mainSize > inlineLimit {
            let warning = projectHint("MEMORY.md exceeds the \(ProjectFormat.bytes(inlineLimit)) inline limit. Move older notes into memory/ so prompts stay complete.", theme: theme)
            warning.textColor = theme.danger
            memoryCard.add(warning)
        }
        for file in snapshot.memoryFiles {
            let row = ProjectFileRow(title: file.name, detail: ProjectFormat.bytes(file.size),
                                     icon: FileIcon.image(for: file.name, theme: theme), theme: theme)
            row.onClick = { [weak self] in self?.open(.memory(file.name)) }
            row.onDelete = { [weak self] in self?.confirmDelete(kind: .memory, name: file.name) }
            memoryCard.add(row)
        }
    }

    private func renderFiles(_ snapshot: ProjectSnapshot) {
        let theme = model.theme
        filesCard.removeAll()
        let upload = ChromeButton(.download, label: "Upload Files", side: 22, glyph: 14) { [weak self] _ in self?.chooseFiles() }
        upload.showsFill = false
        filesCard.add(projectCardHeader("Files", theme: theme, trailing: [upload]))
        filesCard.add(dropZone)
        for file in snapshot.contextFiles {
            let row = ProjectFileRow(title: file.name, detail: ProjectFormat.bytes(file.size),
                                     icon: FileIcon.image(for: file.name, theme: theme), theme: theme)
            row.onClick = { [weak self] in self?.open(.contextFile(file.name)) }
            row.onDelete = { [weak self] in self?.confirmDelete(kind: .contextFile, name: file.name) }
            filesCard.add(row)
        }
    }

    // MARK: Instructions

    func saveInstructions() {
        guard instructionsDirty, !savingInstructions, let target else { return }
        let text = instructionsBox.string
        guard text.utf8.count <= ProjectConfig.maxInstructions else {
            toast("Instructions are too long to save.")
            return
        }
        guard let client = model.sideClient(for: target.id) else {
            toast("Not connected to the project's computer.")
            return
        }
        savingInstructions = true
        updateInstructionsStatus()
        Task { @MainActor [weak self] in
            do {
                let next = try await client.projectSnapshot(.update(ProjectUpdate(project: target.id, instructions: text)))
                guard let self else { return }
                self.savingInstructions = false
                guard self.target == target else { return }
                // Typing since the save started keeps the card edited.
                if self.instructionsBox.string == text { self.instructionsDirty = false }
                self.apply(next)
            } catch {
                self?.savingInstructions = false
                self?.updateInstructionsStatus()
                self?.toast("Couldn't save the instructions: \(ProjectFormat.error(error))")
            }
        }
    }

    // MARK: Memory

    private func beginNewNote() {
        guard memoryNameField == nil else {
            memoryNameField?.begin()
            return
        }
        let field = InlineNameField(text: "note.md", label: "Note name")
        field.onSubmit = { [weak self, weak field] typed in
            guard let self else { return }
            guard let name = ProjectContextRules.memoryName(typed) else {
                self.toast("Use a plain file name, such as decisions.md.")
                field?.resume()
                return
            }
            if self.snapshot?.memoryFiles.contains(where: { $0.name == name }) == true {
                self.memoryNameField = nil
                self.render()
                self.open(.memory(name))
                return
            }
            self.memoryNameField = nil
            guard let target = self.target else { return }
            self.mutate(.writeMemory(project: target.id, name: name, content: ""), failing: "Couldn't create the note") {
                [weak self] in self?.open(.memory(name))
            }
            self.render()
        }
        field.onCancel = { [weak self] in
            self?.memoryNameField = nil
            self?.render()
        }
        memoryNameField = field
        render()
        field.begin()
    }

    // MARK: Editor

    func open(_ document: ProjectContextDocument) {
        guard let target, let snapshot else { return }
        switch document {
        case .mainMemory:
            show(document, text: snapshot.memory)
        case .memory(let name), .contextFile(let name):
            let kind: ProjectFile.Kind = document.isEditable ? .memory : .contextFile
            guard let client = model.sideClient(for: target.id) else {
                toast("Not connected to the project's computer.")
                return
            }
            Task { @MainActor [weak self] in
                do {
                    let reply = try await client.projectRequest(.readFile(project: target.id, kind: kind, name: name))
                    guard case .fileContent(_, let data) = reply else { throw ClientError.unexpectedReply("fileContent") }
                    guard let self, self.target == target else { return }
                    if let text = ProjectContextRules.text(data) {
                        self.show(document, text: text)
                    } else {
                        self.revealOrExplain(name)
                    }
                } catch {
                    self?.toast("Couldn't open \(name): \(ProjectFormat.error(error))")
                }
            }
        }
    }

    private func show(_ document: ProjectContextDocument, text: String) {
        self.document = document
        editor.show(name: document.name, text: text, editable: document.isEditable,
                    deleteLabel: document == .mainMemory ? "Clear" : "Delete")
        render()
        editor.focus()
    }

    private func revealOrExplain(_ name: String) {
        guard let target, target.serverId.isLocal else {
            toast("\(name) isn't text, so it can't be shown here.")
            return
        }
        let url = URL(fileURLWithPath: target.directory, isDirectory: true)
            .appendingPathComponent("files", isDirectory: true).appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            toast("\(name) isn't text, so it can't be shown here.")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func closeDocument() {
        if editor.isDirty, let document, document.isEditable { saveDocument(editor.text) }
        document = nil
        render()
    }

    private func saveDocument(_ text: String) {
        guard let target, let document, document.isEditable else { return }
        mutate(.writeMemory(project: target.id, name: document.name, content: text), failing: "Couldn't save \(document.name)") {
            [weak self] in self?.editor.markSaved(text)
        }
    }

    private func deleteDocument() {
        guard let target, let document else { return }
        switch document {
        case .mainMemory:
            mutate(.writeMemory(project: target.id, name: ProjectFile.mainMemory, content: ""),
                   failing: "Couldn't clear MEMORY.md") { [weak self] in self?.editor.markSaved("") }
        case .memory(let name):
            confirmDelete(kind: .memory, name: name)
        case .contextFile(let name):
            confirmDelete(kind: .contextFile, name: name)
        }
    }

    private func confirmDelete(kind: ProjectFile.Kind, name: String) {
        guard let target else { return }
        Task { @MainActor [weak self] in
            let confirmed = await self?.model.presenter?.confirm(
                title: "Delete \(name)?", message: "Agents in this project won't see it anymore.",
                confirm: "Delete", destructive: true) ?? true
            guard confirmed, let self else { return }
            self.mutate(.deleteFile(project: target.id, kind: kind, name: name), failing: "Couldn't delete \(name)") {
                [weak self] in
                guard let self, self.document?.name == name else { return }
                self.document = nil
                self.render()
            }
        }
    }

    // MARK: Files

    private func chooseFiles() {
        guard snapshot != nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Upload"
        panel.message = "Agents use these files in every thread."
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self, weak panel] response in
            guard response == .OK, let urls = panel?.urls else { return }
            MainActor.assumeIsolated { self?.upload(urls) }
        }
        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    /// Sends each file: small ones in one request, larger ones through an upload the
    /// project then keeps.
    func upload(_ urls: [URL]) {
        guard let target, let client = model.sideClient(for: target.id) else {
            toast("Not connected to the project's computer.")
            return
        }
        let files = urls.filter { !$0.hasDirectoryPath }
        guard !files.isEmpty else {
            toast("Only files can be added, not folders.")
            return
        }
        let session = snapshot?.config.coordinatorSession
        setBusy(true)
        Task { @MainActor [weak self] in
            var latest: ProjectSnapshot?
            for url in files {
                let name = url.lastPathComponent
                do {
                    try ProjectFile.validateName(name)
                    let data = try await Task.detached { try Data(contentsOf: url, options: .mappedIfSafe) }.value
                    if data.count <= Limits.maxFileBytes {
                        latest = try await client.projectSnapshot(.uploadContextFile(project: target.id, name: name, data: data))
                    } else if UInt64(data.count) <= Limits.maxUploadBytes, let session {
                        let path = try await client.upload(session: session, name: name, bytes: data)
                        latest = try await client.projectSnapshot(.importContextUpload(project: target.id, uploadPath: path, name: name))
                    } else {
                        self?.toast("\(name) is too large to add (\(ProjectFormat.bytes(UInt64(data.count)))).")
                    }
                } catch let code as ErrorCode where code == .badPath {
                    self?.toast("\(name) can't be added: rename it without a leading dot or slashes.")
                } catch {
                    self?.toast("Couldn't add \(name): \(ProjectFormat.error(error))")
                }
            }
            guard let self else { return }
            self.setBusy(false)
            if let latest, self.target == target { self.apply(latest) }
        }
    }
}

// MARK: - Views

/// A memory note or shared file: its icon, name and a muted detail, with Delete on hover.
final class ProjectFileRow: ProjectRowView {
    var onDelete: (() -> Void)? { didSet { updateDelete() } }
    private let iconView = NSImageView()
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    private let deleteButton = ChromeButton(.trash, label: "Delete", side: 20, glyph: 13)

    init(title: String, detail: String, icon: NSImage?, theme: AppTheme) {
        titleLabel = makeLabel(title, font: AppFont.body)
        detailLabel = makeLabel(detail, font: AppFont.footnote)
        super.init(frame: .zero)
        self.theme = theme
        iconView.image = icon
        iconView.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        deleteButton.showsFill = false
        deleteButton.isHidden = true
        deleteButton.onPress = { [weak self] _ in self?.onDelete?() }
        deleteButton.translatesAutoresizingMaskIntoConstraints = false
        let text = NSStackView(views: [titleLabel, detailLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        text.translatesAutoresizingMaskIntoConstraints = false
        for view in [iconView, text, deleteButton] as [NSView] { addSubview(view) }
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),
            text.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            text.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            text.trailingAnchor.constraint(equalTo: deleteButton.leadingAnchor, constant: -4),
            deleteButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            deleteButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            deleteButton.widthAnchor.constraint(equalToConstant: 20),
            deleteButton.heightAnchor.constraint(equalToConstant: 20),
            titleLabel.widthAnchor.constraint(lessThanOrEqualTo: text.widthAnchor),
            detailLabel.widthAnchor.constraint(lessThanOrEqualTo: text.widthAnchor),
        ])
        setAccessibilityLabel("\(title), \(detail)")
        themeDidChange()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hoverDidChange() {
        super.hoverDidChange()
        updateDelete()
    }

    private func updateDelete() {
        deleteButton.isHidden = onDelete == nil || !isHovered
    }

    override func themeDidChange() {
        super.themeDidChange()
        titleLabel.textColor = theme.fg
        detailLabel.textColor = theme.fgMuted
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard onDelete != nil else { return nil }
        return [NSAccessibilityCustomAction(name: "Delete") { [weak self] in
            self?.onDelete?()
            return true
        }]
    }
}

/// Where files are dropped to share them with the project's agents: a dashed outline
/// that fills while files are dragged over it.
final class ProjectDropZone: ThemedView {
    var onDrop: (([URL]) -> Void)?
    private let titleLabel = makeLabel("Drag files in", font: AppFont.bodyMedium)
    private let detailLabel = makeLabel("Agents use what's here in every thread.", font: AppFont.footnote)
    private let iconView = NSImageView()
    private let outline = CAShapeLayer()
    private(set) var isTargeted = false { didSet { if isTargeted != oldValue { themeDidChange() } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = Metrics.radiusLarge
        layer?.cornerCurve = .continuous
        outline.fillColor = nil
        outline.lineWidth = 1
        outline.lineDashPattern = [4, 3]
        layer?.addSublayer(outline)
        registerForDraggedTypes([.fileURL])
        iconView.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.alignment = .center
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.maximumNumberOfLines = 0
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let column = NSStackView(views: [iconView, titleLabel, detailLabel])
        column.orientation = .vertical
        column.alignment = .centerX
        column.spacing = 3
        column.edgeInsets = NSEdgeInsets(top: 14, left: 10, bottom: 14, right: 10)
        addSubview(column)
        column.pinEdges(to: self)
        detailLabel.widthAnchor.constraint(lessThanOrEqualTo: column.widthAnchor, constant: -20).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Drop files to share them with agents")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        outline.frame = bounds
        outline.path = CGPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), cornerWidth: Metrics.radiusLarge,
                              cornerHeight: Metrics.radiusLarge, transform: nil)
        let width = max(detailLabel.frame.width, 0)
        if width > 0, detailLabel.preferredMaxLayoutWidth != width {
            detailLabel.preferredMaxLayoutWidth = width
            detailLabel.invalidateIntrinsicContentSize()
        }
    }

    override func themeDidChange() {
        outline.strokeColor = (isTargeted ? theme.accent : theme.border).cgColor
        layer?.backgroundColor = isTargeted ? theme.accentSoft.cgColor : nil
        iconView.image = AppIcon.download.image(size: 16, color: isTargeted ? theme.accent : theme.fgMuted)
        titleLabel.textColor = theme.fg
        detailLabel.textColor = theme.fgMuted
    }

    static func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let accepts = !Self.fileURLs(sender).isEmpty
        isTargeted = accepts
        return accepts ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isTargeted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isTargeted = false
        let urls = Self.fileURLs(sender)
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }
}

/// The Context panel's editor: a header with Back, the file's name, Save and Delete or
/// Clear, over the file's text.
final class ProjectContextEditor: ThemedView {
    var onBack: (() -> Void)?
    var onSave: ((String) -> Void)?
    var onDelete: (() -> Void)?

    private let backButton = ChromeButton(AppIcon.chevronLeft, label: "Back", side: 24, glyph: 14)
    private let nameLabel = makeLabel("", font: AppFont.header)
    private let statusLabel = makeLabel("", font: AppFont.footnote)
    private let saveButton = PillButton("Save", style: .plain)
    private let deleteButton = ChromeButton(.trash, label: "Delete", side: 24, glyph: 14)
    private let box = ProjectTextBox(placeholder: "Write a note for agents in this project.")
    private var saved = ""
    private var editable = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        backButton.showsFill = false
        backButton.onPress = { [weak self] _ in self?.onBack?() }
        deleteButton.showsFill = false
        deleteButton.onPress = { [weak self] _ in self?.onDelete?() }
        saveButton.controlSize = .small
        saveButton.onPress = { [weak self] in self?.save() }
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        box.textView.font = AppFont.mono(12)
        box.textView.onSave = { [weak self] in self?.save() }
        box.onChange = { [weak self] _ in self?.updateStatus() }
        let gap = NSView()
        gap.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [backButton, nameLabel, gap, statusLabel, saveButton, deleteButton])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)
        addSubview(box)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: RightSidebarFooter.innerInset),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -RightSidebarFooter.outerInset),
            header.topAnchor.constraint(equalTo: topAnchor),
            header.heightAnchor.constraint(equalToConstant: 28),
            box.leadingAnchor.constraint(equalTo: leadingAnchor, constant: RightSidebarFooter.innerInset),
            box.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -RightSidebarFooter.outerInset),
            box.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Metrics.gutter),
            box.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.gutter),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var text: String { box.string }
    var isDirty: Bool { editable && box.string != saved }

    func show(name: String, text: String, editable: Bool, deleteLabel: String) {
        self.editable = editable
        saved = text
        nameLabel.stringValue = name
        box.string = text
        box.isEditable = editable
        saveButton.isHidden = !editable
        deleteButton.setAccessibilityLabel(deleteLabel)
        deleteButton.toolTip = deleteLabel
        updateStatus()
    }

    func markSaved(_ text: String) {
        saved = text
        if box.string != text && text.isEmpty { box.string = text }
        updateStatus()
    }

    func focus() {
        window?.makeFirstResponder(box.textView)
    }

    private func save() {
        guard editable else { return }
        onSave?(box.string)
    }

    private func updateStatus() {
        if !editable {
            statusLabel.stringValue = "Read only"
        } else {
            statusLabel.stringValue = isDirty ? "Edited" : ""
        }
        saveButton.isEnabled = isDirty
    }

    override func themeDidChange() {
        box.theme = theme
        nameLabel.textColor = theme.fg
        statusLabel.textColor = theme.fgMuted
    }
}
