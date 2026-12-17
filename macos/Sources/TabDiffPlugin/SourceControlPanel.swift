import AppKit
import TabApp
import TabCore
import TabProtocol

/// The Source Control panel pinned on the right of a repository: branch,
/// commit message, Amend and Commit, and the changed files by group.
@MainActor
public final class SourceControlController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    public weak var host: SourceControlHost?
    public private(set) var model = SourceControlModel()
    public private(set) var isBusy = false
    private var error: String?
    private var stale = true
    private var refreshing = false
    private var refreshAgain = false
    private var amend = false

    private let card = NativePanelCard()

    /// Whether the panel draws its own rounded card; off when the shell
    /// draws the panel's frame.
    public var drawsCard: Bool {
        get { card.drawsCard }
        set { card.drawsCard = newValue }
    }
    private let footer = RightSidebarFooter()
    private var refreshButton: ChromeButton?
    private var viewModeButton: ChromeButton?
    private let spinner = Spinner()
    let messageField = CommitMessageField(placeholder: "Message (⌘↩ to commit)")
    private let amendBox = NSButton(checkboxWithTitle: "Amend", target: nil, action: nil)
    let commitButton = PillButton("Commit")
    /// Has the repository's coding agent write the commit message.
    private lazy var draftButton = ChromeButton(.sparkles, label: "Draft Commit Message with Agent") { [weak self] _ in
        self?.draftCommitMessage()
    }
    private var pushButton: ChromeButton?
    private var pullRequestButton: ChromeButton?
    private let commitRow = NSStackView()
    private let message = NativeMessageView("Loading changes…")
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var scrollFade: ScrollEdgeFade?

    public init(host: SourceControlHost) {
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func loadView() {
        let theme = host?.theme ?? .shared
        card.theme = theme
        view = card
        footer.title = host?.nativeRepository.name ?? "Source Control"
        viewModeButton = footer.addButton(.viewTree, label: "View as Tree") { [weak self] in
            guard let self else { return }
            self.setViewMode(self.model.viewMode == .list ? .tree : .list)
        }
        refreshButton = footer.addButton(.refresh, label: "Refresh") { [weak self] in self?.refresh() }
        pushButton = footer.addButton(.circleArrowUp, label: "Push") { [weak self] in self?.push() }
        pullRequestButton = footer.addButton(.github, label: "Create Pull Request with Agent…") { [weak self] in
            self?.createPullRequest()
        }
        spinner.isHidden = true
        footer.setSpinner(spinner)

        messageField.theme = theme
        messageField.onChange = { [weak self] in self?.updateCommitButton() }
        messageField.onSubmit = { [weak self] in self?.commit() }

        amendBox.target = self
        amendBox.action = #selector(toggleAmend)
        amendBox.font = AppFont.body
        commitButton.onPress = { [weak self] in self?.commit() }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        commitRow.setViews([amendBox, spacer, draftButton, commitButton], in: .leading)
        commitRow.orientation = .horizontal
        commitRow.alignment = .centerY
        commitRow.spacing = Metrics.controlGap

        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 28
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        table.style = .plain
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("change"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Changes")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scrollFade = ScrollEdgeFade(scroll)

        message.theme = theme
        message.placeholderInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        let stack = NSStackView(views: [messageField, commitRow, message, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Metrics.controlGap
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
            messageField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            commitRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            message.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        message.setContentHuggingPriority(.defaultLow, for: .vertical)
        themeDidChange()
        card.onColorsChange = { [weak self] in self?.themeDidChange() }
        setViewMode(host?.sourceControlTree == true ? .tree : .list, persist: false)
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        if stale || model.status == nil { refreshForShowing() }
    }

    /// The panel is on screen again, or for the first time: watches the
    /// repository and reads its status.
    public func didShow() {
        let mode: SourceControlModel.ViewMode = host?.sourceControlTree == true ? .tree : .list
        if mode != model.viewMode { setViewMode(mode, persist: false) }
        host?.watchRepository()
        refreshForShowing()
    }

    // MARK: Events from the app

    /// The repository changed on the server: refreshes when shown, else on
    /// the next showing.
    public func gitChanged() {
        guard isViewLoaded, view.window != nil else {
            stale = true
            return
        }
        refresh()
    }

    /// The side connection opened again: its repository watch is gone.
    public func reconnected() {
        guard isViewLoaded, view.window != nil else {
            stale = true
            return
        }
        // A read in flight went to the old connection: read again after it.
        host?.watchRepository()
        refresh()
    }

    /// Puts the caret in the commit message.
    public func focusMessage() {
        messageField.focus()
    }

    public func themeDidChange() {
        let theme = card.theme
        amendBox.attributedTitle = NSAttributedString(string: "Amend", attributes: [.foregroundColor: theme.fg, .font: AppFont.body])
        amendBox.appearance = theme.nsAppearance
        table.reloadData()
    }

    // MARK: Requests

    /// Reads the working tree status again.
    /// One read runs at a time: a change during it reads once more after it.
    public func refresh() {
        stale = false
        guard !refreshing else {
            refreshAgain = true
            return
        }
        guard let host, let transport = host.nativeTransport else { return }
        let request = GitRequest(repository: host.nativeRepository.id, action: .status(local: true))
        refreshing = true
        Task { [weak self] in
            var reply: GitReply?
            var failure: Error?
            do {
                reply = try await transport.git(request)
            } catch {
                failure = error
            }
            guard let self else { return }
            self.refreshing = false
            if let reply { self.received(reply) }
            if let failure { self.showError(NativeErrors.describe(failure)) }
            if self.refreshAgain {
                self.refreshAgain = false
                self.refresh()
            }
        }
    }

    /// Showing the panel reads the status, unless a read just started.
    private func refreshForShowing() {
        if refreshing { stale = false } else { refresh() }
    }

    func received(_ reply: GitReply) {
        guard case .status(let status) = reply else { return }
        // Showing a repository reads its status again; an unchanged answer
        // keeps the rows as they are.
        if error == nil, status == model.status { return }
        error = nil
        model.setStatus(status)
        render()
    }

    private func showError(_ text: String?) {
        error = text.map { NativeErrors.friendly($0, folder: true) }
        render()
    }

    /// Runs a change the user asked for, then reads the status again.
    private func change(_ action: GitAction, committed: Bool = false) {
        guard let host, !isBusy else { return }
        guard let transport = host.nativeTransport else {
            host.showToast("The repository's server isn't connected.", style: .error)
            return
        }
        setBusy(true)
        error = nil
        let request = GitRequest(repository: host.nativeRepository.id, action: action)
        Task { [weak self] in
            var failure: String?
            do {
                _ = try await transport.git(request)
            } catch {
                failure = NativeErrors.friendly(error, folder: true)
            }
            guard let self else { return }
            self.setBusy(false)
            if let failure {
                if committed {
                    self.host?.showToast(failure, style: .error)
                } else {
                    self.showError(failure)
                }
            } else if committed {
                self.messageField.string = ""
                self.amend = false
                self.amendBox.state = .off
            }
            self.refresh()
            self.host?.repositoryDidChange()
        }
    }

    func stage(_ paths: [String]) { change(.stage(paths.map { ServerPath($0) })) }
    func unstage(_ paths: [String]) { change(.unstage(paths.map { ServerPath($0) })) }

    func discard(_ paths: [String]) {
        host?.confirm(
            title: paths.count == 1 ? "Discard Changes?" : "Discard \(paths.count) Changes?",
            message: SourceControlModel.discardMessage(paths),
            confirmTitle: "Discard",
            destructive: true
        ) { [weak self] confirmed in
            guard confirmed else { return }
            self?.change(.discard(paths.map { ServerPath($0) }))
        }
    }

    // MARK: Agent drafts, push and pull requests

    /// Asks the server's coding agent for a commit message and puts it in the field.
    func draftCommitMessage() {
        guard let host, !isBusy else { return }
        guard let transport = host.nativeTransport else {
            host.showToast("The repository's server isn't connected.", style: .error)
            return
        }
        setBusy(true)
        let request = GitRequest(repository: host.nativeRepository.id, action: .draftCommitMessage)
        Task { [weak self] in
            let result = await Result { try await transport.git(request) }
            guard let self else { return }
            self.setBusy(false)
            switch result {
            case .success(.draft(let draft)):
                self.messageField.string = draft.message
                self.updateCommitButton()
                self.messageField.focus()
            case .success:
                self.host?.showToast("The server gave an unexpected reply.", style: .error)
            case .failure(let error):
                self.host?.showToast(NativeErrors.friendly(error, folder: true), style: .error)
            }
        }
    }

    /// Pushes the branch, publishing it on its remote when it has no upstream yet.
    func push() {
        change(.push(setUpstream: false))
    }

    /// Has the agent write the pull request, asks before opening it, then
    /// pushes the branch and opens it on GitHub.
    func createPullRequest() {
        guard let host, !isBusy else { return }
        guard let transport = host.nativeTransport else {
            host.showToast("The repository's server isn't connected.", style: .error)
            return
        }
        setBusy(true)
        let repository = host.nativeRepository.id
        Task { [weak self] in
            let result = await Result { try await transport.git(GitRequest(repository: repository, action: .draftPullRequest(base: nil))) }
            guard let self else { return }
            self.setBusy(false)
            guard case .success(.draft(let draft)) = result else {
                if case .failure(let error) = result {
                    self.host?.showToast(NativeErrors.friendly(error, folder: true), style: .error)
                } else {
                    self.host?.showToast("The server gave an unexpected reply.", style: .error)
                }
                return
            }
            let preview = draft.body.count > 900 ? String(draft.body.prefix(900)) + "…" : draft.body
            self.host?.confirm(title: "Create Pull Request?", message: "\(draft.title)\n\n\(preview)",
                               confirmTitle: "Create", destructive: false) { [weak self] confirmed in
                guard confirmed else { return }
                self?.openPullRequest(draft, transport: transport, repository: repository)
            }
        }
    }

    /// A pull request's page, only when it is a web address: the URL comes
    /// from the Git host's CLI, and a `file:`, `smb:` or other URL would
    /// open a local app or share instead of a page.
    nonisolated static func pullRequestURL(_ text: String) -> URL? {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private func openPullRequest(_ draft: GitDraft, transport: NativeTransport, repository: RepositoryId) {
        setBusy(true)
        let action = GitAction.pullRequest(.create(title: draft.title, body: draft.body, baseBranch: nil, draft: false))
        Task { [weak self] in
            let result = await Result { try await transport.git(GitRequest(repository: repository, action: action)) }
            guard let self else { return }
            self.setBusy(false)
            switch result {
            case .success(.pullRequest(let pullRequest?)):
                self.host?.showToast("Opened pull request #\(pullRequest.number).", style: .success)
                if let url = Self.pullRequestURL(pullRequest.url) { NSWorkspace.shared.open(url) }
            case .success:
                self.host?.showToast("Opened the pull request.", style: .success)
            case .failure(let error):
                self.host?.showToast(NativeErrors.friendly(error, folder: true), style: .error)
            }
            self.refresh()
            self.host?.repositoryDidChange()
        }
    }

    func commit() {
        guard model.canCommit(message: messageField.string, amend: amend, busy: isBusy) else { return }
        change(.commit(message: messageField.string, stageAll: false, amend: amend), committed: true)
    }

    /// Checks or clears Amend, as clicking the box does.
    func setAmend(_ on: Bool) {
        amendBox.state = on ? .on : .off
        toggleAmend()
    }

    @objc private func toggleAmend() {
        guard !isBusy else {
            amendBox.state = amend ? .on : .off
            return
        }
        amend = amendBox.state == .on
        updateCommitButton()
    }

    private func setBusy(_ busy: Bool) {
        isBusy = busy
        spinner.isHidden = !busy
        refreshButton?.isHidden = busy
        amendBox.isEnabled = !busy
        updateCommitButton()
        table.reloadData()
    }

    // MARK: Drawing

    private func render() {
        guard isViewLoaded else { return }
        if let branch = model.status?.summary.branch, !branch.isEmpty {
            footer.title = branch
        } else {
            footer.title = host?.nativeRepository.name ?? footer.title
        }
        if let error {
            message.setError(error, repositoryIcon: .gitBranch)
            message.isHidden = false
        } else if model.rows.isEmpty {
            if model.status == nil {
                message.set("Loading changes…")
            } else {
                message.setPlaceholder("No changes", detail: "Edits to files in this repository appear here.",
                                       icon: .circleCheck)
            }
            message.isHidden = false
        } else {
            message.isHidden = true
        }
        // Outside a repository there is nothing to commit.
        let outside = error == NativeErrors.notRepository
        messageField.isHidden = outside
        commitRow.isHidden = outside
        scroll.isHidden = model.rows.isEmpty
        table.reloadData()
        updateCommitButton()
    }

    func setViewMode(_ mode: SourceControlModel.ViewMode, persist: Bool = true) {
        if persist { host?.setSourceControlTree(mode == .tree) }
        model.setViewMode(mode)
        viewModeButton?.setGlyph(.icon(mode == .tree ? .viewList : .viewTree))
        footer.needsLayout = true
        let label = mode == .tree ? "View as List" : "View as Tree"
        viewModeButton?.toolTip = label
        viewModeButton?.setAccessibilityLabel(label)
        table.rowHeight = mode == .tree ? ChangeFolderCell.rowHeight : 28
        render()
    }

    private func updateCommitButton() {
        commitButton.title = amend ? "Amend" : "Commit"
        commitButton.isEnabled = model.canCommit(message: messageField.string, amend: amend, busy: isBusy)
        draftButton.isEnabled = !isBusy && !model.rows.isEmpty
        let summary = model.status?.summary
        pushButton?.isHidden = isBusy || summary?.branch == nil || (summary?.upstream != nil && summary?.ahead == 0)
        pullRequestButton?.isHidden = isBusy || summary?.branch == nil
            || summary?.branch == model.status?.defaultBranch
    }

    public func numberOfRows(in tableView: NSTableView) -> Int { model.rows.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard model.rows.indices.contains(row) else { return nil }
        switch model.rows[row] {
        case .header(let group):
            let identifier = NSUserInterfaceItemIdentifier("group")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? ChangeGroupCell) ?? ChangeGroupCell()
            cell.identifier = identifier
            cell.theme = card.theme
            cell.configure(group: group, count: model.files(in: group).count, collapsed: model.collapsed.contains(group), busy: isBusy)
            cell.onToggle = { [weak self] in
                self?.model.toggle(group)
                self?.render()
            }
            cell.onBulk = { [weak self] in
                guard let self else { return }
                let paths = self.model.paths(in: group)
                if group == .staged { self.unstage(paths) } else { self.stage(paths) }
            }
            return cell
        case .folder(let group, let path, let depth):
            let identifier = NSUserInterfaceItemIdentifier("folder")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? ChangeFolderCell) ?? ChangeFolderCell()
            cell.identifier = identifier
            cell.theme = card.theme
            cell.configure(path: path, name: NativePath.basename(path),
                           depth: depth, expanded: model.isExpanded(path, in: group))
            cell.setAccessibilityLabel("\(path), folder, \(model.isExpanded(path, in: group) ? "expanded" : "collapsed")")
            cell.onActivate = { [weak self] in
                self?.model.toggleFolder(path, in: group)
                self?.render()
            }
            return cell
        case .file(let group, let index):
            guard let entry = model.file(index) else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("file")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? ChangeFileCell) ?? ChangeFileCell()
            cell.identifier = identifier
            cell.theme = card.theme
            cell.configure(entry: entry, group: group, busy: isBusy, tree: model.viewMode == .tree)
            let path = entry.file.path.rawValue
            cell.onOpen = { [weak self] in
                guard let self, !self.isBusy else { return }
                self.host?.openDiff(path: path, staged: group == .staged)
            }
            cell.onStage = { [weak self] in self?.stage([path]) }
            cell.onUnstage = { [weak self] in self?.unstage([path]) }
            cell.onDiscard = { [weak self] in self?.discard([path]) }
            return cell
        }
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
}

/// The multi-line commit message: a dark inset field that grows from three
/// to eight lines, with a placeholder; Cmd+Return submits.
final class CommitMessageField: ThemedView, NSTextViewDelegate {
    let textView = PlaceholderTextView()
    private let scroll = NSScrollView()
    private var heightConstraint: NSLayoutConstraint?
    var onChange: (() -> Void)?
    var onSubmit: (() -> Void)?
    private static let padding: CGFloat = 8

    init(placeholder: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        textView.placeholder = placeholder
        textView.font = AppFont.body
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.delegate = self
        textView.setAccessibilityLabel("Commit message")
        textView.onCommandReturn = { [weak self] in self?.onSubmit?() }
        textView.onFocusChange = { [weak self] in self?.needsDisplay = true }
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        let height = heightAnchor.constraint(equalToConstant: Self.height(lines: 3))
        heightConstraint = height
        NSLayoutConstraint.activate([
            height,
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.padding),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.padding),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: Self.padding),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.padding),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static var lineHeight: CGFloat {
        let font = AppFont.body
        return (font.ascender - font.descender + font.leading).rounded(.up)
    }

    private static func height(lines: Int) -> CGFloat {
        CGFloat(lines) * lineHeight + padding * 2
    }

    var string: String {
        get { textView.string }
        set {
            textView.string = newValue
            textChanged()
        }
    }

    func focus() {
        window?.makeFirstResponder(textView)
    }

    override func themeDidChange() {
        textView.textColor = theme.fg
        textView.insertionPointColor = theme.fg
        textView.placeholderColor = theme.fgDim
        textView.typingAttributes = [.font: AppFont.body, .foregroundColor: theme.fg]
        needsDisplay = true
        textView.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Metrics.radiusMedium, yRadius: Metrics.radiusMedium)
        theme.surface.setFill()
        path.fill()
        let editing = window?.firstResponder === textView
        (editing ? theme.accent : theme.border).setStroke()
        path.lineWidth = editing ? 1.5 : Metrics.border
        path.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        focus()
    }

    func textDidChange(_ notification: Notification) {
        textChanged()
    }

    private func textChanged() {
        if let container = textView.textContainer, let layout = textView.layoutManager {
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container).height
            let lines = Int((used / Self.lineHeight).rounded(.up))
            heightConstraint?.constant = Self.height(lines: min(max(lines, 3), 8))
        }
        textView.needsDisplay = true
        onChange?()
    }
}

/// A plain text view with a placeholder and a Cmd+Return hook.
final class PlaceholderTextView: NSTextView {
    var placeholder = ""
    var placeholderColor = NSColor.placeholderTextColor
    var onCommandReturn: (() -> Void)?
    var onFocusChange: (() -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: font ?? AppFont.body, .foregroundColor: placeholderColor]
        (placeholder as NSString).draw(at: NSPoint(x: textContainerInset.width, y: textContainerInset.height), withAttributes: attributes)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isCommandReturn(event), window?.firstResponder === self {
            onCommandReturn?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if isCommandReturn(event) {
            onCommandReturn?()
            return
        }
        super.keyDown(with: event)
    }

    private func isCommandReturn(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        return (event.keyCode == 36 || event.keyCode == 76) && flags == .command
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        onFocusChange?()
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        onFocusChange?()
        return accepted
    }
}

/// A group heading: chevron, title with count, and Stage All or Unstage All.
final class ChangeGroupCell: ThemedView {
    private let chevron = NSImageView()
    private let title = makeLabel("", font: AppFont.header)
    private let bulk = TextGlyphButton("", tooltip: "")
    var onToggle: (() -> Void)?
    var onBulk: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bulk.onPress = { [weak self] in self?.onBulk?() }
        chevron.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chevron)
        addSubview(title)
        addSubview(bulk)
        NSLayoutConstraint.activate([
            chevron.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 12),
            chevron.heightAnchor.constraint(equalToConstant: 12),
            title.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: 6),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: bulk.leadingAnchor, constant: -4),
            bulk.trailingAnchor.constraint(equalTo: trailingAnchor),
            bulk.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(group: SourceControlModel.Group, count: Int, collapsed: Bool, busy: Bool) {
        title.stringValue = "\(group.title) (\(count))"
        chevron.image = (collapsed ? AppIcon.chevronRight : AppIcon.chevronDown).image(size: 12)
        bulk.setLabel(group.bulkTitle)
        bulk.isEnabled = !busy
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(group.title), \(count) files")
    }

    override func themeDidChange() {
        title.textColor = theme.fgMuted
        chevron.contentTintColor = theme.fgMuted
    }

    /// Claims the click so the table doesn't take it and swallow the mouse up.
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onToggle?()
    }

    override func accessibilityPerformPress() -> Bool {
        onToggle?()
        return true
    }
}

extension TextGlyphButton {
    func setLabel(_ text: String) {
        title = text
        setTitleColor(AppTheme.shared.fgMuted)
        toolTip = text
        setAccessibilityLabel(text)
    }
}

/// A collapsible Git folder: an @hugocxl/icons folder beside an SF Symbol chevron.
final class ChangeFolderCell: HoverView {
    static let indent: CGFloat = 12
    static let rowHeight: CGFloat = 24
    static func iconX(depth: Int) -> CGFloat { 20 + CGFloat(depth) * indent }

    var onActivate: (() -> Void)?
    private var path = ""
    private var name = ""
    private var depth = 0
    private var expanded = false
    private var folderIcon: NSImage?
    private var chevron: NSImage?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(path: String, name: String, depth: Int, expanded: Bool) {
        self.path = path
        self.name = name
        self.depth = depth
        self.expanded = expanded
        themeDidChange()
        needsDisplay = true
    }

    override func themeDidChange() {
        folderIcon = FileIcon.image(for: path, isDirectory: true, isExpanded: expanded, theme: theme, artwork: .mark)
        chevron = (expanded ? AppIcon.chevronDown : AppIcon.chevronRight).image(size: 11)?.tinted(theme.fgDim)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHovered {
            let rect = bounds.insetBy(dx: 0, dy: 0.5)
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: Metrics.radiusMedium, yRadius: Metrics.radiusMedium)
            theme.hover.setFill()
            path.fill()
        }
        var x = Self.iconX(depth: depth) - 16
        let midY = bounds.midY
        if let chevron {
            let size = chevron.size
            let frame = NSRect(x: (x + (12 - size.width) / 2).rounded(), y: (midY - size.height / 2).rounded(),
                               width: size.width, height: size.height)
            chevron.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        x += 16
        if let glyph = folderIcon {
            glyph.draw(in: NSRect(x: x, y: midY - 7, width: 14, height: 14),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let textX = Self.iconX(depth: depth) + 14 + 6
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: AppFont.body, .foregroundColor: theme.fg, .paragraphStyle: style]
        let text = NSAttributedString(string: name, attributes: attributes)
        let height = text.size().height
        text.draw(in: NSRect(x: textX, y: midY - height / 2, width: max(bounds.width - textX - 4, 0), height: height))
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onActivate?()
    }

    override func accessibilityPerformPress() -> Bool {
        onActivate?()
        return true
    }
}

/// A changed file with status, line counts and actions on hover.
final class ChangeFileCell: HoverView {
    private let fileIcon = NSImageView()
    private var filePath = ""
    private let letter = makeLabel("", font: AppFont.system(13, weight: .semibold))
    private let name = makeLabel("", font: AppFont.body)
    private let folder = makeLabel("", font: AppFont.body)
    private let added = makeLabel("", font: AppFont.footnote)
    private let removed = makeLabel("", font: AppFont.footnote)
    /// Stage, Unstage and Discard, made on the first hover: sizing buttons
    /// is costly, and every row the table adds would pay for them.
    private var actions: (stack: NSStackView, stage: IconButton, unstage: IconButton, discard: IconButton)?
    private var rowLeading: NSLayoutConstraint?
    private let row = NSStackView()
    private var showsTree = false
    private var group = SourceControlModel.Group.changes
    private var busy = false
    private var tone = SourceControlModel.Tone.modified
    var onOpen: (() -> Void)?
    var onStage: (() -> Void)?
    var onUnstage: (() -> Void)?
    var onDiscard: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        letter.alignment = .center
        name.lineBreakMode = .byTruncatingMiddle
        folder.lineBreakMode = .byTruncatingHead
        name.setContentCompressionResistancePriority(.defaultHigh - 1, for: .horizontal)
        folder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        folder.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for view in [fileIcon, letter, name, folder, added, removed] { row.addArrangedSubview(view) }
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.setHuggingPriority(.defaultLow, for: .horizontal)
        addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        let leading = row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4)
        rowLeading = leading
        NSLayoutConstraint.activate([
            leading, row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        letter.widthAnchor.constraint(equalToConstant: 14).isActive = true
        fileIcon.imageScaling = .scaleProportionallyDown
        fileIcon.setAccessibilityElement(false)
        fileIcon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        fileIcon.heightAnchor.constraint(equalToConstant: 14).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(entry: GitFileStatus, group: SourceControlModel.Group, busy: Bool, tree: Bool = false) {
        let path = entry.file.path.rawValue
        filePath = path
        if showsTree != tree {
            row.removeArrangedSubview(letter)
            letter.removeFromSuperview()
            row.insertArrangedSubview(letter, at: tree ? 5 : 1)
            showsTree = tree
        }
        let depth = path.split(separator: "/").count - 1
        rowLeading?.constant = tree ? ChangeFolderCell.iconX(depth: depth) : 4
        folder.isHidden = tree
        name.setContentHuggingPriority(tree ? .defaultLow : .defaultHigh, for: .horizontal)
        let code = SourceControlModel.letter(entry.file, in: group)
        tone = SourceControlModel.tone(code, in: group)
        letter.stringValue = String(code)
        name.stringValue = NativePath.basename(path)
        folder.stringValue = NativePath.parent(path)
        let stat = group == .staged ? entry.staged : entry.unstaged
        if stat.binary {
            added.stringValue = "Binary"
            removed.stringValue = ""
        } else {
            added.stringValue = stat.additions.map { "+\($0)" } ?? ""
            removed.stringValue = stat.deletions.map { "−\($0)" } ?? ""
        }
        added.isHidden = added.stringValue.isEmpty
        removed.isHidden = removed.stringValue.isEmpty
        self.group = group
        self.busy = busy
        updateActions()
        alphaValue = 1
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(path), \(group.title)")
        themeDidChange()
    }

    override func themeDidChange() {
        fileIcon.image = FileIcon.image(for: filePath, theme: theme)
        switch tone {
        case .conflict: letter.textColor = theme.danger
        case .added: letter.textColor = theme.diffAdd
        case .deleted: letter.textColor = theme.diffRemove
        case .renamed: letter.textColor = theme.accent
        case .modified: letter.textColor = theme.warning
        }
        name.textColor = theme.fg
        folder.textColor = theme.fgMuted
        added.textColor = added.stringValue == "Binary" ? theme.fgMuted : theme.diffAdd
        removed.textColor = theme.diffRemove
        needsDisplay = true
    }

    override func hoverDidChange() {
        if isHovered, actions == nil { makeActions() }
        updateActions()
        needsDisplay = true
    }

    private func makeActions() {
        let stage = IconButton(.plus, label: "Stage", side: 20)
        let unstage = IconButton(.minus, label: "Unstage", side: 20)
        let discard = IconButton(.reset, label: "Discard", side: 20)
        stage.onPress = { [weak self] in self?.onStage?() }
        unstage.onPress = { [weak self] in self?.onUnstage?() }
        discard.onPress = { [weak self] in self?.onDiscard?() }
        let stack = NSStackView(views: [stage, unstage, discard])
        stack.orientation = .horizontal
        stack.spacing = ChromeButton.gap
        row.addArrangedSubview(stack)
        actions = (stack, stage, unstage, discard)
    }

    private func updateActions() {
        guard let actions else { return }
        actions.stack.isHidden = !isHovered
        actions.stage.isHidden = group == .staged
        actions.unstage.isHidden = group != .staged
        actions.discard.isHidden = group == .staged || group == .conflicts
        for button in [actions.stage, actions.unstage, actions.discard] { button.isEnabled = !busy }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovered else { return }
        theme.hover.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: Metrics.radiusSmall, yRadius: Metrics.radiusSmall).fill()
    }

    /// Claims the click so the table doesn't take it and swallow the mouse up.
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onOpen?()
    }

    override func accessibilityPerformPress() -> Bool {
        onOpen?()
        return true
    }
}
