import TabMobileKit
import TabProtocol
import UIKit

/// A terminal pane: the terminal above the keyboard, a glass button back to
/// live output while reading history, the reason when the program ended, and
/// a find bar that searches the whole history on the Mac.
final class TerminalPaneViewController: UIViewController {
    let controller: TerminalController
    private let server: ServerModel
    private var terminalView: TerminalView!
    private let liveButton = UIButton(configuration: .glass())
    private let statusPill = UIButton(configuration: .glass())
    private var lastAppearance: (CGFloat, String, Bool)?
    private var findBar: TerminalFindBar?
    private var search = TerminalSearch()
    /// Waits for typing to pause before searching, so each key doesn't start a search on the Mac.
    private var pendingQuery: Task<Void, Never>?

    init(controller: TerminalController, server: ServerModel) {
        self.controller = controller
        self.server = server
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        let preferences = Preferences.shared
        let dark = traitCollection.userInterfaceStyle == .dark
        terminalView = TerminalView(controller: controller, fontSize: preferences.fontSize,
                                    scheme: preferences.scheme(dark: dark), dark: dark)
        terminalView.keyboardLayout = preferences.keyboardLayout
        terminalView.onFontSizeChange = { size in Preferences.shared.fontSize = size }
        terminalView.onFind = { [weak self] in self?.showFind() }
        terminalView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(terminalView)

        liveButton.configuration?.image = UIImage(systemName: "arrow.down.to.line")
        liveButton.configuration?.title = "Live"
        liveButton.configuration?.imagePadding = 6
        liveButton.configuration?.cornerStyle = .capsule
        liveButton.accessibilityHint = "Scrolls back to live output."
        liveButton.addAction(UIAction { [weak self] _ in self?.controller.scrollToBottom() }, for: .primaryActionTriggered)
        liveButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(liveButton)

        statusPill.configuration?.cornerStyle = .capsule
        statusPill.configuration?.imagePadding = 8
        statusPill.translatesAutoresizingMaskIntoConstraints = false
        statusPill.isUserInteractionEnabled = false
        view.addSubview(statusPill)

        NSLayoutConstraint.activate([
            terminalView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            terminalView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            terminalView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            terminalView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            liveButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            liveButton.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -16),
            liveButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            statusPill.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            statusPill.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -16),
        ])
        view.keyboardLayoutGuide.usesBottomSafeArea = true
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) { (self: Self, _) in
            self.setNeedsUpdateProperties()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard findBar == nil else { return }
        if UIDevice.current.userInterfaceIdiom == .phone || view.window?.windowScene?.keyWindow != nil {
            terminalView.becomeFirstResponder()
        }
    }

    /// Follows preferences and the terminal's state; runs again when they change.
    override func updateProperties() {
        super.updateProperties()
        let preferences = Preferences.shared
        let dark = traitCollection.userInterfaceStyle == .dark
        let appearance = (preferences.fontSize, dark ? preferences.darkTheme : preferences.lightTheme, dark)
        if lastAppearance.map({ $0 != appearance }) ?? false {
            terminalView.apply(fontSize: appearance.0, scheme: preferences.scheme(dark: dark), dark: dark)
        }
        lastAppearance = appearance
        terminalView.keyboardLayout = preferences.keyboardLayout
        view.backgroundColor = terminalView.backgroundColor
        server.terminalColors = terminalView.terminalColors

        liveButton.isHidden = !controller.scrolledBack
        switch controller.state {
        case .ended(let reason):
            statusPill.isHidden = false
            statusPill.configuration?.image = UIImage(systemName: "stop.circle")
            statusPill.configuration?.title = reason
        case .attaching where controller.grid == nil:
            statusPill.isHidden = false
            statusPill.configuration?.image = nil
            statusPill.configuration?.title = "Connecting…"
        case .detached where server.status != .connected:
            statusPill.isHidden = false
            statusPill.configuration?.image = UIImage(systemName: "wifi.exclamationmark")
            statusPill.configuration?.title = "Reconnecting…"
        default:
            statusPill.isHidden = true
        }
    }

    /// Focus the terminal, as when its pane is chosen.
    func focus() {
        terminalView.becomeFirstResponder()
    }

    /// The pane's own commands, for the tab's menu: find, copying and clearing.
    func paneMenu() -> UIMenu {
        let find = UIAction(title: "Find…", image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
            self?.showFind()
        }
        let copyScreen = UIAction(title: "Copy Screen", image: UIImage(systemName: "rectangle.on.rectangle")) { [weak self] _ in
            self?.terminalView.copyScreen()
        }
        let hasOutput = controller.grid?.lastOutputText != nil
        let copyOutput = UIAction(title: "Copy Last Output", image: UIImage(systemName: "text.below.photo"),
                                  attributes: hasOutput ? [] : .disabled) { [weak self] _ in
            self?.terminalView.copyLastOutput()
        }
        if !hasOutput { copyOutput.subtitle = "Needs shell integration on the Mac" }
        let clear = UIAction(title: "Clear", image: UIImage(systemName: "eraser")) { [weak self] _ in
            self?.controller.clear()
        }
        return UIMenu(title: "Terminal", options: .displayInline, children: [find, copyScreen, copyOutput, clear])
    }

    // MARK: Find

    /// Opens the find bar, or focuses it when it is open.
    func showFind() {
        if let findBar {
            findBar.field.becomeFirstResponder()
            return
        }
        let bar = TerminalFindBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.onQueryChange = { [weak self] query in self?.queryChanged(query) }
        bar.onCaseChange = { [weak self] matchCase in
            guard let self else { return }
            search.ignoreCase = !matchCase
            restartSearch()
        }
        bar.onStep = { [weak self] older in self?.step(older: older) }
        bar.onDone = { [weak self] in self?.closeFind() }
        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
        ])
        findBar = bar
        bar.field.becomeFirstResponder()
        UIAccessibility.post(notification: .layoutChanged, argument: bar.field)
    }

    private func closeFind() {
        pendingQuery?.cancel()
        pendingQuery = nil
        search = TerminalSearch()
        terminalView.search = nil
        findBar?.removeFromSuperview()
        findBar = nil
        terminalView.becomeFirstResponder()
    }

    private func queryChanged(_ query: String) {
        search.query = query
        pendingQuery?.cancel()
        pendingQuery = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.restartSearch()
        }
    }

    private func restartSearch() {
        pendingQuery?.cancel()
        pendingQuery = nil
        let request = search.restart()
        showSearch()
        if let request { fetch(request) }
    }

    private func fetch(_ request: TerminalSearch.Request) {
        Task { [weak self, controller] in
            let result: Result<SearchPage, Error>
            do {
                result = .success(try await controller.searchHistory(request))
            } catch {
                result = .failure(error)
            }
            self?.receive(request, result)
        }
    }

    private func receive(_ request: TerminalSearch.Request, _ result: Result<SearchPage, Error>) {
        guard findBar != nil else { return }
        let hadMatch = search.currentMatch != nil
        let next = search.receive(request, result)
        if !hadMatch, search.currentMatch != nil { revealCurrent() }
        showSearch()
        if let next { fetch(next) }
    }

    private func step(older: Bool) {
        guard search.currentMatch != nil else {
            if search.pending == nil { restartSearch() }
            return
        }
        search.step(older: older)
        revealCurrent()
        showSearch()
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func revealCurrent() {
        guard let match = search.currentMatch else { return }
        controller.reveal(match, total: search.totalRows)
    }

    private func showSearch() {
        terminalView.search = search
        findBar?.show(counter: search.counter, hasMatches: !search.matches.isEmpty)
        if UIAccessibility.isVoiceOverRunning, search.pending == nil, !search.counter.isEmpty {
            UIAccessibility.post(notification: .announcement, argument: search.counter)
        }
    }
}
