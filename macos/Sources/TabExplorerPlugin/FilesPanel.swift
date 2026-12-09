import AppKit
import TabApp
import TabCore
import TabProtocol

/// The Files panel pinned on the right of a repository: the repository's tree,
/// listed lazily from its server and kept current from file watch events.
@MainActor
public final class FilesPanelController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    public weak var host: FilesPanelHost?
    /// The server folder shown instead of the repository's, such as the
    /// focused Home terminal's; set with `show(root:)`.
    public private(set) var root: ServerPath?
    public private(set) var tree = FilesTree()
    private(set) var rows: [FilesTree.Row] = []
    private var edit: Edit?
    private var error: String?

    private enum Edit: Equatable {
        case rename(String)
        case newFile(String)
        case newFolder(String)
    }

    private let card = NativePanelCard()

    /// Whether the panel draws its own rounded card; off when the shell
    /// draws the panel's frame.
    public var drawsCard: Bool {
        get { card.drawsCard }
        set { card.drawsCard = newValue }
    }
    private let footer = RightSidebarFooter()
    private let editArea = NSStackView()
    private let editLabel = makeLabel("", font: AppFont.footnote)
    private(set) var newItemField: InlineNameField?
    private(set) var renameField: InlineNameField?
    private let statusLabel = makeLabel("", font: AppFont.footnote)
    private let emptyView = NativeMessageView()
    let table = FilesTableView()
    private let scroll = NSScrollView()
    private var scrollFade: ScrollEdgeFade?

    public init(host: FilesPanelHost) {
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func loadView() {
        card.theme = host?.theme ?? .shared
        view = card
        footer.title = shownRepository?.name ?? "Files"
        let buttons: [(AppIcon, String, () -> Void)] = [
            (.filePlus, "New File", { [weak self] in self?.beginNewItem(folder: false) }),
            (.folderPlus, "New Folder", { [weak self] in self?.beginNewItem(folder: true) }),
            (.foldVertical, "Collapse All", { [weak self] in self?.collapseAll() }),
            (.refresh, "Refresh", { [weak self] in self?.refreshAll() }),
        ]
        for (icon, label, action) in buttons {
            _ = footer.addButton(icon, label: label, action: action)
        }

        editArea.orientation = .vertical
        editArea.alignment = .leading
        editArea.spacing = 4
        editArea.addArrangedSubview(editLabel)
        editArea.isHidden = true
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 0

        table.controller = self
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = FilesCellView.rowHeight
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        table.style = .plain
        table.allowsEmptySelection = true
        table.usesAutomaticRowHeights = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Files")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scrollFade = ScrollEdgeFade(scroll)

        emptyView.theme = card.theme
        emptyView.placeholderInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        emptyView.isHidden = true
        let stack = NSStackView(views: [editArea, statusLabel, emptyView, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        card.addSubview(footer)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -RightSidebarFooter.outerInset),
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            editArea.widthAnchor.constraint(equalTo: stack.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            emptyView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        applyColors()
        card.onColorsChange = { [weak self] in self?.themeDidChange() }
        updateStatus()
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        watch()
        ensureRoot()
    }

    /// The repository, with `root` standing in for its folder.
    private var shownRepository: NativeRepository? {
        guard var repository = host?.nativeRepository else { return nil }
        guard let root else { return repository }
        repository.path = root.rawValue
        let name = NativePath.basename(root.rawValue)
        repository.name = name.isEmpty ? root.rawValue : name
        return repository
    }

    private func watch() {
        guard let root else {
            host?.watchRepositoryFiles()
            return
        }
        send(.watch, root: root)
    }

    /// Sends a request that only needs to arrive, such as a watch.
    private func send(_ action: FilesAction, root: ServerPath?) {
        guard let host, let transport = host.nativeTransport else { return }
        let request = FilesRequest(repository: host.nativeRepository.id, root: root, action: action)
        Task { _ = try? await transport.files(request) }
    }

    // MARK: Events from the app

    /// Shows the server folder `root` instead of the repository's, or the
    /// repository's again for `nil`, listing it from the top.
    public func show(root: ServerPath?) {
        guard root != self.root else { return }
        if let old = self.root { send(.unwatch, root: old) }
        self.root = root
        tree = FilesTree()
        rows = []
        error = nil
        cancelEdit()
        footer.title = shownRepository?.name ?? footer.title
        table.reloadData()
        updateStatus()
        guard isViewLoaded, view.window != nil else { return }
        watch()
        ensureRoot()
    }

    /// Files changed on the repository's server: lists the affected folders again.
    public func filesChanged(_ changes: FileChanges) {
        guard changes.root == root else { return }
        for path in tree.refresh(paths: changes.paths.map(\.rawValue), rescan: changes.rescan) {
            list(path)
        }
        changed()
    }

    /// The side connection opened again: lists everything shown again.
    public func reconnected() {
        if root != nil { watch() }
        tree.retry()
        error = nil
        filesChanged(FileChanges(rescan: true))
    }

    /// The repository was renamed.
    public func currentRepositoryDidChange() {
        footer.title = shownRepository?.name ?? footer.title
    }

    /// The theme changed.
    public func themeDidChange() {
        applyColors()
        table.reloadData()
    }

    /// Selects `path`, the file the focused editor shows, expanding its folders.
    public func reveal(path: String) {
        guard tree.selected != path else { return }
        for folder in tree.reveal(path) { list(folder) }
        changed()
        scrollToSelection()
    }

    /// Gives the tree the keyboard.
    public func focus() {
        view.window?.makeFirstResponder(table)
    }

    /// Lists the root if nothing is shown yet.
    public func ensureRoot() {
        if tree.request("") {
            list("")
            return
        }
        guard rows.isEmpty else { return }
        filesChanged(FileChanges(rescan: true))
    }

    // MARK: Requests

    private func list(_ path: String) {
        guard let host, let transport = host.nativeTransport else { return }
        let root = root
        let request = FilesRequest(repository: host.nativeRepository.id, root: root, action: .list(ServerPath(path)))
        Task { [weak self] in
            do {
                let reply = try await transport.files(request)
                guard self?.root == root else { return }
                self?.listed(path, reply)
            } catch {
                guard self?.root == root else { return }
                self?.failed(NativeErrors.describe(error))
            }
        }
    }

    func listed(_ path: String, _ reply: FilesReply) {
        guard case .entries(let entries) = reply else {
            failed(NativeErrors.unexpectedReply)
            return
        }
        error = nil
        if tree.setEntries(path, entries) { list(path) }
        changed()
    }

    private func failed(_ message: String) {
        tree.retry()
        error = NativeErrors.friendly(message, folder: true)
        updateStatus()
    }

    /// Runs a change to the repository's files, then lists the folders it touched.
    private func mutate(_ action: FilesAction, touched: [String], then: (() -> Void)? = nil) {
        guard let host else { return }
        guard let transport = host.nativeTransport else {
            host.showToast("The repository's server isn't connected.", style: .error)
            return
        }
        let root = root
        let request = FilesRequest(repository: host.nativeRepository.id, root: root, action: action)
        Task { [weak self] in
            do {
                _ = try await transport.files(request)
                guard let self, self.root == root else { return }
                for path in self.tree.refresh(paths: touched, rescan: false) { self.list(path) }
                self.changed()
                then?()
            } catch {
                self?.error = NativeErrors.friendly(error, folder: false)
                self?.updateStatus()
            }
        }
    }

    // MARK: Actions

    /// Opens a file in an editor, or expands or collapses a folder.
    func open(_ path: String) {
        guard tree.node(path)?.isDirectory == true else {
            openEditor(path)
            return
        }
        if tree.isExpanded(path) {
            tree.collapse(path)
        } else if tree.expand(path) {
            list(path)
        }
        changed()
    }

    /// Opens a file in an editor: by its absolute path under `root`, which
    /// the app makes relative to the repository again.
    private func openEditor(_ path: String) {
        let path = root.map { NativePath.join($0.rawValue, path) } ?? path
        host?.openEditor(path: path, line: nil, column: nil)
    }

    func click(row: Int) {
        guard rows.indices.contains(row) else { return }
        let path = rows[row].node.path
        if case .rename(let editing) = edit, editing == path { return }
        cancelEdit()
        view.window?.makeFirstResponder(table)
        tree.selected = path
        open(path)
        table.reloadData()
    }

    private func collapseAll() {
        tree.collapseAll()
        changed()
    }

    private func refreshAll() {
        error = nil
        filesChanged(FileChanges(rescan: true))
        if rows.isEmpty, tree.request("") { list("") }
    }

    func beginNewItem(folder: Bool) {
        let directory = tree.selectedDirectory
        if tree.request(directory) { list(directory) }
        cancelEdit()
        edit = folder ? .newFolder(directory) : .newFile(directory)
        let place = directory.isEmpty ? "/" : directory
        editLabel.stringValue = folder ? "New folder in \(place)" : "New file in \(place)"
        let field = InlineNameField(text: "", label: folder ? "New folder name" : "New file name")
        field.translatesAutoresizingMaskIntoConstraints = false
        field.heightAnchor.constraint(equalToConstant: Metrics.controlHeight).isActive = true
        configure(field)
        editArea.addArrangedSubview(field)
        field.widthAnchor.constraint(equalTo: editArea.widthAnchor).isActive = true
        newItemField = field
        editArea.isHidden = false
        error = nil
        updateStatus()
        field.begin()
    }

    func beginRename(_ path: String) {
        cancelEdit()
        tree.selected = path
        edit = .rename(path)
        error = nil
        updateStatus()
        guard let index = rows.firstIndex(where: { $0.node.path == path }) else { return }
        table.scrollRowToVisible(index)
        table.reloadData(forRowIndexes: IndexSet(integer: index), columnIndexes: IndexSet(integer: 0))
        guard let cell = table.view(atColumn: 0, row: index, makeIfNecessary: true) as? FilesCellView else { return }
        let field = InlineNameField(text: NativePath.basename(path), label: "Name")
        configure(field)
        renameField = field
        cell.showEditor(field)
        field.begin()
    }

    private func configure(_ field: InlineNameField) {
        field.onSubmit = { [weak self, weak field] name in
            guard let self, let field else { return }
            if !self.submit(name) { field.resume() }
        }
        field.onCancel = { [weak self] in self?.cancelEdit(returnFocus: true) }
        field.onChange = { [weak self] in
            guard let self, self.error != nil else { return }
            self.error = nil
            self.updateStatus()
        }
    }

    /// Creates or renames with `name`; `false` when the name is refused.
    private func submit(_ name: String) -> Bool {
        guard let edit else { return true }
        guard NativePath.isValidName(name) else {
            showEditError("Enter a name without path separators.")
            return false
        }
        let directory: String
        switch edit {
        case .rename(let path): directory = NativePath.parent(path)
        case .newFile(let dir), .newFolder(let dir): directory = dir
        }
        guard tree.isLoaded(directory) else {
            showEditError("Wait for the folder listing before choosing a name.")
            return false
        }
        let path = NativePath.join(directory, name)
        if tree.node(path) != nil, edit != .rename(path) {
            showEditError("A file or folder with this name already exists.")
            return false
        }
        cancelEdit(returnFocus: true)
        switch edit {
        case .rename(let from) where from != path:
            mutate(.rename(path: ServerPath(from), name: ServerPath(name)), touched: [from, path])
        case .rename:
            break
        case .newFile:
            mutate(.write(path: ServerPath(path), content: ""), touched: [path]) { [weak self] in
                self?.openEditor(path)
            }
        case .newFolder:
            mutate(.mkdir(ServerPath(path)), touched: [path])
        }
        return true
    }

    private func showEditError(_ message: String) {
        error = message
        updateStatus()
    }

    private func cancelEdit(returnFocus: Bool = false) {
        guard let current = edit else { return }
        edit = nil
        if let newItemField {
            newItemField.onCancel = nil
            newItemField.removeFromSuperview()
            self.newItemField = nil
        }
        editArea.isHidden = true
        if case .rename = current, let renameField {
            renameField.onCancel = nil
            renameField.removeFromSuperview()
            self.renameField = nil
            table.reloadData()
        }
        if returnFocus { view.window?.makeFirstResponder(table) }
        updateStatus()
    }

    func confirmDelete(_ path: String) {
        let name = NativePath.basename(path)
        host?.confirm(
            title: "Delete “\(name)”?",
            message: "It moves to the Trash on the computer that has the repository.",
            confirmTitle: "Delete",
            destructive: true
        ) { [weak self] confirmed in
            guard confirmed else { return }
            self?.mutate(.delete([ServerPath(path)]), touched: [path])
        }
    }

    func menu(forRow row: Int) -> NSMenu? {
        guard rows.indices.contains(row), let repository = shownRepository else { return nil }
        let node = rows[row].node
        tree.selected = node.path
        table.reloadData()
        let menu = NSMenu()
        if !node.isDirectory {
            menu.addItem(ActionMenuItem("Open") { [weak self] in self?.open(node.path) })
            menu.addItem(.separator())
        }
        menu.addItem(ActionMenuItem("New File…") { [weak self] in self?.beginNewItem(folder: false) })
        menu.addItem(ActionMenuItem("New Folder…") { [weak self] in self?.beginNewItem(folder: true) })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Rename…") { [weak self] in self?.beginRename(node.path) })
        menu.addItem(ActionMenuItem("Delete") { [weak self] in self?.confirmDelete(node.path) })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Copy Path") { Self.copy(repository.absolutePath(node.path)) })
        menu.addItem(ActionMenuItem("Copy Relative Path") { Self.copy(node.path) })
        if repository.isLocal {
            menu.addItem(ActionMenuItem("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: repository.absolutePath(node.path))])
            })
        }
        return menu
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Handles a key in the tree; `false` lets it go on.
    func key(_ event: NSEvent) -> Bool {
        guard edit == nil else { return false }
        let selected = tree.selected
        let horizontal: Bool
        switch Int(event.keyCode) {
        case 126: tree.step(forward: false); horizontal = false
        case 125: tree.step(forward: true); horizontal = false
        case 123: tree.left(); horizontal = true
        case 124:
            if let folder = tree.right() { list(folder) }
            horizontal = true
        case 36, 76:
            guard let selected else { return true }
            open(selected)
            return true
        case 120:
            guard let selected else { return true }
            beginRename(selected)
            return true
        case 51 where event.modifierFlags.contains(.command):
            guard let selected else { return true }
            confirmDelete(selected)
            return true
        default:
            return false
        }
        if horizontal { changed() } else { table.reloadData() }
        scrollToSelection()
        return true
    }

    // MARK: Drawing

    private func changed() {
        rows = tree.visible()
        for row in rows where row.node.isDirectory && tree.isExpanded(row.node.path) && tree.request(row.node.path) {
            list(row.node.path)
        }
        guard isViewLoaded else { return }
        table.reloadData()
        updateStatus()
    }

    private func scrollToSelection() {
        guard let selected = tree.selected, let index = rows.firstIndex(where: { $0.node.path == selected }) else { return }
        table.scrollRowToVisible(index)
    }

    private func updateStatus() {
        guard isViewLoaded else { return }
        let missing = error == NativeErrors.folderNotFound && rows.isEmpty
        let empty = error == nil && rows.isEmpty && tree.isLoaded("")
        if missing {
            emptyView.setPlaceholder(NativeErrors.folderNotFound, detail: "This folder was moved or deleted.",
                                     icon: .folder)
        } else if empty {
            emptyView.setPlaceholder("Empty folder", detail: "Files you add to this folder appear here.",
                                     icon: .folderOpen)
        }
        emptyView.isHidden = !(missing || empty)
        scroll.isHidden = !emptyView.isHidden
        if missing {
            statusLabel.isHidden = true
        } else if let error {
            statusLabel.stringValue = error
            statusLabel.textColor = card.theme.danger
            statusLabel.isHidden = false
        } else if !tree.isLoaded("") {
            statusLabel.stringValue = "Loading…"
            statusLabel.textColor = card.theme.fgMuted
            statusLabel.isHidden = false
        } else {
            statusLabel.isHidden = true
        }
    }

    private func applyColors() {
        editLabel.textColor = card.theme.fgMuted
        updateStatus()
    }

    // MARK: Table

    public func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("file")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? FilesCellView) ?? FilesCellView()
        cell.identifier = identifier
        cell.theme = card.theme
        let item = rows[row]
        cell.configure(
            node: item.node,
            depth: item.depth,
            expanded: tree.isExpanded(item.node.path),
            selected: tree.selected == item.node.path
        )
        if case .rename(let path) = edit, path == item.node.path, let renameField {
            cell.showEditor(renameField)
        } else {
            cell.hideEditor()
        }
        return cell
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
}

/// The tree's table: clicks, keys and context menus go to the controller,
/// which owns the selection.
final class FilesTableView: NSTableView {
    weak var controller: FilesPanelController?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        guard row >= 0 else {
            window?.makeFirstResponder(self)
            return
        }
        controller?.click(row: row)
    }

    override func keyDown(with event: NSEvent) {
        let handled = controller?.key(event) ?? false
        if !handled { super.keyDown(with: event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        return controller?.menu(forRow: row)
    }
}

/// One tree row, drawn directly: chevron, folder or file glyph and name,
/// with hover and selection fills.
class FilesCellView: HoverView {
    /// The Explorer keeps @hugocxl/icons' two-tone file artwork; file icons
    /// elsewhere, Source Control's tree included, use its stroke set.
    class var artwork: AppIcon.Artwork { .duotone }
    private var node = FilesTree.Node(path: "", name: "", isDirectory: false, dimmed: false)
    private var depth = 0
    private var expanded = false
    private var selected = false
    private weak var editor: InlineNameField?
    private var fileIcon: NSImage?
    private var chevron: NSImage?

    static let indent: CGFloat = 12
    static let rowHeight: CGFloat = 24
    static func iconX(depth: Int) -> CGFloat { 20 + CGFloat(depth) * indent }

    func configure(node: FilesTree.Node, depth: Int, expanded: Bool, selected: Bool) {
        self.node = node
        self.depth = depth
        self.expanded = expanded
        self.selected = selected
        themeDidChange()
        setAccessibilityElement(true)
        setAccessibilityRole(node.isDirectory ? .group : .row)
        setAccessibilityLabel(node.name)
        needsDisplay = true
    }

    override func themeDidChange() {
        let artwork = Self.artwork
        fileIcon = FileIcon.image(for: node.path, isDirectory: node.isDirectory, isExpanded: expanded, theme: theme,
                                  artwork: artwork)
        chevron = node.isDirectory
            ? (expanded ? AppIcon.chevronDown : AppIcon.chevronRight).image(size: 11)?.tinted(theme.fgDim)
            : nil
        needsDisplay = true
    }

    private var textX: CGFloat { Self.iconX(depth: depth) + 14 + 6 }

    func showEditor(_ field: InlineNameField) {
        guard editor !== field else { return }
        hideEditor()
        field.frame = NSRect(x: textX - 4, y: 1, width: max(bounds.width - textX, 40), height: bounds.height - 2)
        field.autoresizingMask = [.width]
        addSubview(field)
        editor = field
        needsDisplay = true
    }

    func hideEditor() {
        guard let editor else { return }
        if editor.superview === self { editor.removeFromSuperview() }
        self.editor = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: Metrics.radiusMedium, yRadius: Metrics.radiusMedium)
        if selected {
            theme.surface.setFill()
            path.fill()
            theme.cardBorder.setStroke()
            path.lineWidth = Metrics.border
            path.stroke()
        } else if isHovered {
            theme.hover.setFill()
            path.fill()
        }
        var x = Self.iconX(depth: depth) - 16
        let midY = bounds.midY
        if let chevron {
            // At its own proportions, centered in the chevron's 12pt column.
            let size = chevron.size
            let frame = NSRect(x: (x + (12 - size.width) / 2).rounded(), y: (midY - size.height / 2).rounded(),
                               width: size.width, height: size.height)
            chevron.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        x += 16
        let color = node.dimmed ? theme.fgMuted : theme.fg
        if let glyph = fileIcon {
            glyph.draw(in: NSRect(x: x, y: midY - 7, width: 14, height: 14),
                                     from: .zero, operation: .sourceOver, fraction: node.dimmed ? 0.5 : 1, respectFlipped: true, hints: nil)
        }
        guard editor == nil else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: AppFont.body, .foregroundColor: color, .paragraphStyle: style]
        let text = NSAttributedString(string: node.name, attributes: attributes)
        let height = text.size().height
        text.draw(in: NSRect(x: textX, y: midY - height / 2, width: max(bounds.width - textX - 4, 0), height: height))
    }
}
