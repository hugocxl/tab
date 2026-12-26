import AppKit
import TabCore

/// A profile's browsing history as a sheet: search, open, delete and clear.
@MainActor
final class BrowserHistoryDialog: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let history: BrowserHistoryStore
    private let onOpen: (String) -> Void
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 460), styleMask: [.titled, .resizable],
                                backing: .buffered, defer: true)
    private let search = SearchField(placeholder: "Search history")
    private let table = HistoryTable()
    private let empty = makeLabel("", font: AppFont.body)
    private let delete = PillButton("Delete")
    private let clear = PillButton("Clear…")
    private var entries: [BrowserHistoryEntry] = []
    private static var open: BrowserHistoryDialog?

    static func present(history: BrowserHistoryStore, profile: String, on window: NSWindow?, onOpen: @escaping (String) -> Void) {
        guard let window, open == nil else { return }
        let dialog = BrowserHistoryDialog(history: history, profile: profile, onOpen: onOpen)
        open = dialog
        window.beginSheet(dialog.panel) { _ in open = nil }
    }

    private init(history: BrowserHistoryStore, profile: String, onOpen: @escaping (String) -> Void) {
        self.history = history
        self.onOpen = onOpen
        super.init()
        let theme = AppTheme.shared
        panel.appearance = theme.nsAppearance
        panel.minSize = NSSize(width: 420, height: 300)
        let title = makeLabel("History — \(profile)", font: AppFont.title)
        search.onChange = { [weak self] _ in self?.reload() }
        search.onSubmit = { [weak self] in self?.openRow(self?.table.selectedRow ?? -1, orFirst: true) }

        let column = NSTableColumn(identifier: .init("page"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 38
        table.style = .inset
        table.backgroundColor = .clear
        table.allowsMultipleSelection = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.onDelete = { [weak self] in self?.deleteSelected() }
        table.onReturn = { [weak self] in self?.openRow(self?.table.selectedRow ?? -1, orFirst: false) }
        table.setAccessibilityLabel("Visited pages")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        empty.textColor = theme.fgMuted
        empty.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(empty)

        delete.onPress = { [weak self] in self?.deleteSelected() }
        clear.onPress = { [weak self] in self?.showClearMenu() }
        let done = PillButton("Done", style: .primary) { [weak self] in self?.close() }
        done.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [clear, delete, NSView(), done])
        buttons.spacing = 8
        let stack = NSStackView(views: [title, search, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 16, right: 20)
        let background = ThemedBackground(color: { $0.bg })
        background.addSubview(stack)
        stack.pinEdges(to: background)
        NSLayoutConstraint.activate([search, scroll, buttons].map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40) } + [
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        panel.contentView = background
        panel.setContentSize(NSSize(width: 600, height: 460))
        panel.initialFirstResponder = search.field
        reload()
    }

    private func reload() {
        entries = history.visits(matching: search.stringValue)
        table.reloadData()
        empty.isHidden = !entries.isEmpty
        empty.stringValue = search.stringValue.isEmpty ? "No pages visited yet" : "No matching pages"
        clear.isEnabled = !history.entries.isEmpty
        selectionChanged()
    }

    private func selectionChanged() { delete.isEnabled = table.selectedRow >= 0 }

    private func close() { panel.sheetParent?.endSheet(panel) }

    @objc private func openClicked() { openRow(table.clickedRow, orFirst: false) }

    private func openRow(_ row: Int, orFirst: Bool) {
        let row = entries.indices.contains(row) ? row : orFirst ? 0 : -1
        guard entries.indices.contains(row) else { return }
        let url = entries[row].url
        close()
        onOpen(url)
    }

    private func deleteSelected() {
        let rows = table.selectedRowIndexes
        guard let first = rows.first else { return }
        history.remove(Set(rows.compactMap { entries.indices.contains($0) ? entries[$0].url : nil }))
        reload()
        if !entries.isEmpty { table.selectRowIndexes([min(first, entries.count - 1)], byExtendingSelection: false) }
    }

    private func showClearMenu() {
        let menu = NSMenu()
        let now = Date()
        menu.addItem(BrowserMenuItem("Last Hour") { [weak self] in self?.clear(since: now.addingTimeInterval(-3600)) })
        menu.addItem(BrowserMenuItem("Today") { [weak self] in self?.clear(since: Calendar.current.startOfDay(for: now)) })
        menu.addItem(BrowserMenuItem("All History…") { [weak self] in self?.confirmClearAll() })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: clear.bounds.height + 4), in: clear)
    }

    private func clear(since date: Date) {
        history.clear(since: date)
        reload()
    }

    private func confirmClearAll() {
        let alert = NSAlert()
        alert.messageText = "Clear all history?"
        alert.informativeText = "This removes every page this profile visited and the bookmarks imported into it. Cookies and logins stay."
        alert.window.appearance = AppTheme.shared.nsAppearance
        alert.addButton(withTitle: "Clear History").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: panel) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.history.clear()
            self?.reload()
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableViewSelectionDidChange(_ notification: Notification) { selectionChanged() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("page")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? HistoryCell ?? HistoryCell(id)
        cell.show(entries[row])
        return cell
    }
}

private final class HistoryTable: NSTableView {
    var onDelete: (() -> Void)?
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117: onDelete?()
        case 36, 76: onReturn?()
        default: super.keyDown(with: event)
        }
    }
}

private final class HistoryCell: NSTableCellView {
    private let title = makeLabel("", font: AppFont.body)
    private let address = makeLabel("", font: AppFont.footnote)
    private let date = makeLabel("", font: AppFont.footnote)
    private static let format: DateFormatter = {
        let format = DateFormatter()
        format.dateStyle = .medium
        format.timeStyle = .short
        format.doesRelativeDateFormatting = true
        return format
    }()

    init(_ id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        for label in [title, address] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        title.textColor = AppTheme.shared.fg
        address.textColor = AppTheme.shared.fgMuted
        date.textColor = AppTheme.shared.fgMuted
        date.setContentCompressionResistancePriority(.required, for: .horizontal)
        let text = NSStackView(views: [title, address])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let row = NSStackView(views: [text, NSView(), date])
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        row.pinEdges(to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ entry: BrowserHistoryEntry) {
        title.stringValue = entry.title ?? BrowserAddress.host(ofURL: entry.url) ?? entry.url
        address.stringValue = entry.url
        toolTip = entry.url
        date.stringValue = Self.format.string(from: entry.lastVisit)
    }
}
