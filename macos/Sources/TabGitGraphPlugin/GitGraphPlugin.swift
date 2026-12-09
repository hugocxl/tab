import AppKit
import TabApp
import TabCore
import TabProtocol

/// Principal class loaded dynamically from `git-graph.bundle`.
@objc(TabGitGraphPluginFactory)
@MainActor
public final class GitGraphPluginFactory: TabPluginFactory {
    public required init() {
        super.init()
    }

    public override func makePlugin() -> any TabPlugin {
        GitGraphPlugin()
    }
}

/// The Git Graph plugin: adds the Git Graph tab to the right sidebar.
@MainActor
public final class GitGraphPlugin: TabPlugin {
    public let id: PluginId = .gitGraph
    private weak var panelContent: RepositoryPanelContent<GitGraphController>?

    public init() {}

    public func activate(context: PluginContext) {
        let panel = PluginSidebarPanel(
            id: "gitGraph",
            pluginId: id,
            title: "Git Graph",
            icon: .gitGraph,
            order: 25
        ) { [weak self] model in
            let content = RepositoryPanelContent<GitGraphController>(
                panelId: "gitGraph",
                make: { [weak model] repository in
                    guard !repository.home, let host = model?.repositoryHost(repository.id) else { return nil }
                    let controller = GitGraphController(host: host)
                    controller.drawsCard = false
                    return (controller, host)
                },
                placeholder: .init(title: "No repository in Home",
                                   detail: "Open a Git repository to see its commit history here.",
                                   icon: .gitGraph),
                onShow: { $0.didShow() },
                onFocus: { $0.focus() }
            )
            self?.panelContent = content
            return content
        }
        context.registerSidebarPanel(panel)

        context.onGitChanged { [weak self] repository in
            self?.panelContent?.controller(for: repository)?.gitChanged()
        }

        context.onReconnected { [weak self, weak model = context.model] server in
            guard let model, let panelContent = self?.panelContent else { return }
            let repositories = Set(model.state.repositories.filter { $0.serverId == server }.map(\.id))
            for repository in repositories {
                panelContent.controller(for: repository)?.reconnected()
            }
        }
    }

    public func deactivate() {
        panelContent = nil
    }
}
