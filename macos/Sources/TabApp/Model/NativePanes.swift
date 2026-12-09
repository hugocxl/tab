import AppKit
import TabClient
import TabCore
import TabProtocol

/// What the native editor and plugin panels/panes of one repository need from the app.
@MainActor
public final class RepositoryHost: FilesPanelHost, SourceControlHost, GitGraphHost, EditorHost, DiffHost {
    unowned let model: AppModel
    public let repository: RepositoryId

    init(model: AppModel, repository: RepositoryId) {
        self.model = model
        self.repository = repository
    }

    public var nativeRepository: NativeRepository {
        let found = model.state.repository(repository)
        return NativeRepository(
            id: repository, name: found.map { model.title(of: $0) } ?? "", path: found?.directory.rawValue ?? "",
            serverId: found?.serverId ?? .local, isLocal: found?.serverId.isLocal ?? true
        )
    }

    public var nativeTransport: NativeTransport? {
        model.sideClient(for: repository).map { ServerAPITransport($0) }
    }

    public var theme: AppTheme { model.theme }

    public func showToast(_ message: String, style: Toast.Style) {
        model.presenter?.showToast(message, style: style)
    }

    public func confirm(title: String, message: String, confirmTitle: String, destructive: Bool, completion: @escaping (Bool) -> Void) {
        ConfirmSheet.present(on: model.presenter?.window, title: title, message: message, confirm: confirmTitle,
                             destructive: destructive, theme: model.theme, completion: completion)
    }

    // MARK: Files

    public func openEditor(path: String, line: Int?, column: Int?) {
        model.openEditor(repository: repository, path: path, line: line, column: column)
    }

    public func watchRepositoryFiles() {
        guard let side = model.sideClient(for: repository) else { return }
        let repository = repository
        Task { _ = try? await side.files(FilesRequest(repository: repository, action: .watch)) }
    }

    // MARK: Source Control

    public var sourceControlTree: Bool { model.appearance.sourceControlTree }

    public func setSourceControlTree(_ enabled: Bool) {
        model.updateAppearance { $0.sourceControlTree = enabled }
    }

    public func openDiff(path: String, staged: Bool) {
        model.openDiff(repository: repository, path: path, staged: staged)
    }

    public func repositoryDidChange() {
        model.gitChanged(repository)
    }

    // MARK: Git Graph

    public var supportsGitGraph: Bool { model.sideClient(for: repository)?.supports(.gitGraph) ?? false }

    // MARK: Editor and diff

    public var codeFont: NSFont { NativeStyle.codeFont(model.terminalSettings) }

    public func editorTitleDidChange(_ title: String, dirty: Bool) {
        model.notify(.state)
    }
}

extension AppModel {
    /// The host shared by a repository's native panels and panes.
    public func repositoryHost(_ repository: RepositoryId) -> RepositoryHost {
        if let existing = repositoryHosts[repository] { return existing }
        let host = RepositoryHost(model: self, repository: repository)
        repositoryHosts[repository] = host
        return host
    }

    /// Registers the built-in editor, browser and simulator pane kinds.
    /// Explorer and Diff View register themselves lazily when their plugins are installed.
    func registerNativeContent() {
        panes.register(.editor) { context in
            guard case .editor(let path) = context.pane.content else { return PlaceholderPaneController(context: context) }
            if let copy = RemoteFileCopy.url(for: path) {
                let host = RemoteCopyHost(model: context.model, repository: context.repository.id, path: copy.path)
                let content = EditorPaneContent(host: host, path: copy.path)
                _ = content.view
                content.controller.textView.isEditable = false
                return content
            }
            let host = context.model.repositoryHost(context.repository.id)
            return EditorPaneContent(host: host, path: path)
        }
        panes.register(.browser) { context in
            guard case .browser(let state) = context.pane.content else { return PlaceholderPaneController(context: context) }
            return BrowserPaneContent(pane: context.pane.id, state: state, model: context.model)
        }
        panes.register(.simulator) { context in
            guard case .simulator(let state) = context.pane.content else { return PlaceholderPaneController(context: context) }
            return SimulatorPaneController(pane: context.pane.id, state: state, model: context.model,
                                           server: context.repository.serverId)
        }
    }

    /// Files changed on a repository's server: active plugins and editors follow.
    func filesChanged(_ repository: RepositoryId, _ changes: FileChanges) {
        plugins.dispatchFilesChanged(repository, changes)
        guard changes.root == nil else { return }
        for editor in editors(in: repository) { editor.controller.filesChanged(changes) }
    }

    /// Home's Files panel shows the focused terminal's folder, since Home's
    /// tabs belong to no repository.
    func updateFilesRoot() {
        plugins.dispatchUpdateFilesRoot(currentRepository)
    }

    /// The repository changed: active plugins and the cards follow.
    public func gitChanged(_ repository: RepositoryId) {
        plugins.dispatchGitChanged(repository)
        refreshGit(repository)
    }

    /// The side connection is back: native content and plugins list everything again.
    func nativeReconnected(_ server: ServerId) {
        plugins.dispatchReconnected(server)
        let repositories = Set(state.repositories.filter { $0.serverId == server }.map(\.id))
        for repository in repositories {
            for editor in editors(in: repository) { editor.controller.reconnected() }
        }
        simulatorsChanged(server)
    }

    /// A server's simulators booted, stopped, came or went: its simulator panes follow.
    func simulatorsChanged(_ server: ServerId) {
        for (id, controller) in panes.all where state.paneServer(id) == server {
            (controller as? SimulatorPaneController)?.simulatorsChanged()
        }
    }

    private func editors(in repository: RepositoryId) -> [EditorPaneContent] {
        panes.all.compactMap { id, controller in
            state.paneRepository(id) == repository ? controller as? EditorPaneContent : nil
        }
    }

    /// Waits for draft bytes before normal application termination.
    func flushAgentDrafts() async throws {
        for controller in panes.all.compactMap({ $0.1 as? AgentPaneController }) {
            try await controller.flushDraft()
        }
    }

    /// Editors with unsaved changes, asked about before quitting.
    public var openEditors: [EditorPaneController] {
        panes.all.compactMap { ($0.1 as? EditorPaneContent)?.controller }
    }
}
