import AppKit
import TabApp
import TabCore
import TabProtocol

/// Principal class loaded dynamically from `explorer.bundle`.
@objc(TabExplorerPluginFactory)
@MainActor
public final class ExplorerPluginFactory: TabPluginFactory {
    public required init() {
        super.init()
    }

    public override func makePlugin() -> any TabPlugin {
        ExplorerPlugin()
    }
}

/// The Files explorer plugin: adds the Files tab to the right sidebar.
@MainActor
public final class ExplorerPlugin: TabPlugin {
    public let id: PluginId = .explorer
    private weak var panelContent: RepositoryPanelContent<FilesPanelController>?

    public init() {}

    public func activate(context: PluginContext) {
        let panel = PluginSidebarPanel(
            id: "files",
            pluginId: id,
            title: "Files",
            icon: .folder,
            shortcut: .toggleFiles,
            order: 10
        ) { [weak self] model in
            let content = RepositoryPanelContent<FilesPanelController>(
                panelId: "files",
                make: { [weak model] repository in
                    guard let host = model?.repositoryHost(repository.id) else { return nil }
                    let controller = FilesPanelController(host: host)
                    controller.drawsCard = false
                    return (controller, host)
                },
                onShow: { $0.ensureRoot() },
                onFocus: { $0.focus() }
            )
            self?.panelContent = content
            return content
        }
        context.registerSidebarPanel(panel)

        context.onFilesChanged { [weak self] repository, changes in
            self?.panelContent?.controller(for: repository)?.filesChanged(changes)
        }

        context.onReconnected { [weak self, weak model = context.model] server in
            guard let model, let panelContent = self?.panelContent else { return }
            let repositories = Set(model.state.repositories.filter { $0.serverId == server }.map(\.id))
            for repository in repositories {
                panelContent.controller(for: repository)?.reconnected()
            }
        }

        context.onUpdateFilesRoot { [weak self, weak model = context.model] repository in
            guard repository.home, let model,
                  let controller = self?.panelContent?.controller(for: repository.id) else { return }
            let supported = model.sideClient(for: repository.id)?.supports(.fileRoots) ?? false
            controller.show(root: supported ? model.newPaneDirectory(in: repository) : nil)
        }
    }

    public func deactivate() {
        panelContent = nil
    }
}
