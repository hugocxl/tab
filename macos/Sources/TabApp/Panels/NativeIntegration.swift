import AppKit
import TabCore
import TabProtocol

/// Sends native panel requests through the shell's `ServerAPI` side client.
public final class ServerAPITransport: NativeTransport {
    public let api: ServerAPI

    public init(_ api: ServerAPI) {
        self.api = api
    }

    public func git(_ request: GitRequest) async throws -> GitReply { try await api.git(request) }
    public func files(_ request: FilesRequest) async throws -> FilesReply { try await api.files(request) }
}

/// A right panel that shows one controller per repository, such as Explorer or
/// Source Control, switching with the current repository. Controllers and
/// their hosts are made once per repository and kept.
@MainActor
public final class RepositoryPanelContent<Controller: NSViewController>: RightPanelContent {
    /// Makes a repository's controller and the host it reports to, which the
    /// panel keeps alive; `nil` shows `placeholder` for that repository.
    public typealias Factory = @MainActor (Repository) -> (controller: Controller, host: AnyObject)?

    /// The empty-state card shown for a repository the panel has nothing for,
    /// such as Source Control in Home.
    public struct Placeholder {
        public let title: String
        public let detail: String
        public let icon: AppIcon

        public init(title: String, detail: String, icon: AppIcon) {
            self.title = title
            self.detail = detail
            self.icon = icon
        }
    }

    public let panelId: String
    public let view: NSView = FlippedView()
    private let make: Factory
    private let placeholder: Placeholder?
    /// Made the first time a repository has no controller.
    private var placeholderView: NativeMessageView?
    private var entries: [RepositoryId: (controller: Controller, host: AnyObject)] = [:]
    public private(set) var current: Controller?
    private let onShow: @MainActor (Controller) -> Void
    private let onFocus: @MainActor (Controller) -> Void

    public init(panelId: String, make: @escaping Factory,
                placeholder: Placeholder? = nil,
                onShow: @escaping @MainActor (Controller) -> Void = { _ in },
                onFocus: @escaping @MainActor (Controller) -> Void = { $0.view.window?.makeFirstResponder($0.view) }) {
        self.panelId = panelId
        self.make = make
        self.placeholder = placeholder
        self.onShow = onShow
        self.onFocus = onFocus
    }

    /// The controller made for `repository`, to route its events.
    public func controller(for repository: RepositoryId) -> Controller? { entries[repository]?.controller }

    /// Every controller made so far.
    public var controllers: [Controller] { entries.values.map(\.controller) }

    public func currentRepositoryDidChange(_ repository: Repository?) {
        current?.view.removeFromSuperview()
        current = nil
        guard let repository, let entry = entries[repository.id] ?? make(repository) else {
            showPlaceholder(repository != nil)
            return
        }
        showPlaceholder(false)
        entries[repository.id] = entry
        current = entry.controller
        view.addSubview(entry.controller.view)
        entry.controller.view.pinEdges(to: view)
        onShow(entry.controller)
    }

    private func showPlaceholder(_ shown: Bool) {
        guard shown, let placeholder else {
            placeholderView?.isHidden = true
            return
        }
        let message = placeholderView ?? NativeMessageView()
        if placeholderView == nil {
            placeholderView = message
            view.addSubview(message)
            message.pinEdges(to: view)
        }
        message.setPlaceholder(placeholder.title, detail: placeholder.detail, icon: placeholder.icon)
        message.isHidden = false
    }

    /// Forgets repositories that no longer exist.
    public func retain(_ repositories: Set<RepositoryId>) {
        for id in entries.keys where !repositories.contains(id) {
            if entries[id]?.controller === current {
                current?.view.removeFromSuperview()
                current = nil
            }
            entries[id] = nil
        }
    }

    public func didShow() {
        if let current { onShow(current) }
    }

    public func didHide() {}

    public func focusContent() {
        if let current { onFocus(current) }
    }
}

/// An editor pane in a pane card.
@MainActor
public final class EditorPaneContent: PaneContentController, EditorLocationReceiver {
    public let controller: EditorPaneController
    private let host: EditorHost
    public var titleDidChange: (() -> Void)?

    public init(host: EditorHost, path: String) {
        self.host = host
        controller = EditorPaneController(host: host, path: path)
        controller.onTitleChange = { [weak self] in self?.titleDidChange?() }
    }

    public var view: NSView { controller.view }
    public var title: String { controller.paneTitle }
    public var icon: NSImage? { FileIcon.image(for: controller.path, theme: .shared, size: Metrics.glyph) }
    public func focusContent() { controller.focus() }
    public func didShow() { controller.didShow() }

    /// Puts the caret at `line` and `column`, once the file is read.
    public func reveal(line: Int?, column: Int?) {
        guard let line else { return }
        controller.go(line: line, column: column ?? 1)
    }
    public func didHide() {}

    public func willClose() async -> Bool {
        await withCheckedContinuation { continuation in
            controller.willClose { continuation.resume(returning: $0) }
        }
    }
}
