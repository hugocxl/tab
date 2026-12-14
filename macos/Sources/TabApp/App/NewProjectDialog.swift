import AppKit
import TabCore
import TabProtocol

/// New Project: a project's name, icon, what it is for and, when
/// more than this Mac could keep it, its computer, as a sheet.
@MainActor
final class NewProjectDialog: NSObject {
    /// The icons a project can start with; the first is the default.
    static let icons: [AppIcon] = [
        .layers, .sparkles, .brain, .lightbulb, .star, .globe, .code, .cpu, .database, .listTodo, .folder, .terminal,
    ]

    private unowned let model: AppModel
    private let panel: NSPanel
    private let name = InsetTextField(value: "", placeholder: "Project name", label: "Name", width: 340)
    private let summary = InsetTextField(value: "", placeholder: "Optional", label: "What do you want to work on?",
                                         width: 340, height: 84, multiline: true)
    private let host = PopUp(items: [], selected: "", label: "Computer")
    private var iconButtons: [(icon: AppIcon, button: ChromeButton)] = []
    private var icon: AppIcon = NewProjectDialog.icons[0]
    private let spinner = NSProgressIndicator()
    private let error = makeLabel("", font: AppFont.footnote)
    private let cancel = PillButton("Cancel")
    private let create = PillButton("Create", style: .primary)
    /// Where the project goes when no picker shows.
    private let defaultHost: ServerId
    private var creating = false
    private static var open: NewProjectDialog?

    static func present(model: AppModel, on window: NSWindow?) {
        guard let window, open == nil else { return }
        let dialog = NewProjectDialog(model: model)
        open = dialog
        window.beginSheet(dialog.panel) { _ in open = nil }
    }

    private init(model: AppModel) {
        self.model = model
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.titled], backing: .buffered, defer: true)
        let hosts = model.availableProjectHosts
        let current = model.currentRepository.serverId
        defaultHost = hosts.first { $0.id == current && $0.ready }?.id ?? .local
        super.init()
        panel.appearance = AppTheme.shared.nsAppearance
        let title = makeLabel("New Project", font: AppFont.title)
        cancel.onPress = { [weak self] in self?.close() }
        cancel.keyEquivalent = "\u{1b}"
        create.onPress = { [weak self] in self?.submit() }
        name.onChange = { [weak self] _ in self?.error.isHidden = true }
        error.textColor = AppTheme.shared.danger
        error.isHidden = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        let icons = NSStackView(views: Self.icons.map { icon in
            let button = ChromeButton(icon, label: icon.rawValue, side: 26, glyph: 14)
            button.onPress = { [weak self] _ in self?.select(icon) }
            iconButtons.append((icon, button))
            return button
        })
        icons.spacing = 2
        select(icon)

        host.setItems(hosts.map { PopUp.Item(id: $0.id.description, title: $0.ready ? $0.name : "\($0.name) (not connected)") },
                      selected: defaultHost.description)

        let buttons = NSStackView(views: [spinner, NSView(), cancel, create])
        buttons.spacing = 8
        var rows: [NSView] = [title, row("Name", name), row("Icon", icons), row("Goal", summary)]
        // One computer needs no choosing.
        if model.hasMultipleHostsConfigured { rows.append(row("Computer", host)) }
        rows += [error, buttons]
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 16, right: 20)
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        summary.field.toolTip = "What do you want to work on?"
        let background = ThemedBackground(color: { $0.bg })
        background.addSubview(stack)
        stack.pinEdges(to: background)
        panel.contentView = background
        panel.initialFirstResponder = name.field
    }

    private func row(_ label: String, _ control: NSView) -> NSView {
        let text = makeLabel(label, font: AppFont.body, color: AppTheme.shared.fgMuted)
        text.alignment = .right
        text.widthAnchor.constraint(equalToConstant: 72).isActive = true
        let stack = NSStackView(views: [text, control])
        stack.spacing = 12
        stack.alignment = control === summary ? .top : .centerY
        return stack
    }

    private func select(_ icon: AppIcon) {
        self.icon = icon
        for entry in iconButtons { entry.button.isOn = entry.icon == icon }
    }

    /// The computer the project goes on: the picker's choice when it shows.
    private var targetHost: ServerId {
        guard model.hasMultipleHostsConfigured else { return defaultHost }
        return model.availableProjectHosts.first { $0.id.description == host.selectedId }?.id ?? defaultHost
    }

    private func setCreating(_ creating: Bool) {
        self.creating = creating
        create.isEnabled = !creating
        cancel.isEnabled = !creating
        name.field.isEnabled = !creating
        summary.field.isEnabled = !creating
        host.isEnabled = !creating
        if creating { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    private func fail(_ message: String) {
        error.stringValue = message
        error.isHidden = false
        setCreating(false)
    }

    private func submit() {
        guard !creating else { return }
        let projectName = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !projectName.isEmpty else {
            panel.makeFirstResponder(name.field)
            return fail("Enter a name.")
        }
        guard projectName.count <= ProjectConfig.maxName else { return fail("Use a shorter name.") }
        let description = summary.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard description.utf8.count <= ProjectConfig.maxDescription else { return fail("Shorten what you want to work on.") }
        let request = ProjectCreate(name: projectName, icon: icon.rawValue, description: description,
                                    coordinatorAutoResetTokens: ProjectConfig.defaultCoordinatorAutoResetTokens,
                                    routing: .dynamicDefault)
        let server = targetHost
        error.isHidden = true
        setCreating(true)
        Task {
            switch await model.createProject(request, on: server) {
            case .success:
                if !model.rightSidebarVisible {
                    model.selectRightPanel(ProjectRightPanelId.threads)
                }
                close()
            case .failure(let failure): fail(failure.message)
            }
        }
    }

    private func close() {
        panel.sheetParent?.endSheet(panel)
    }
}
