import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// The Projects list: new projects from the phone, and each project's threads
/// and info from its card's menu.
extension TabListViewController {
    /// Opens the New Project sheet, on the shown Mac when the list shows one.
    func makeNewProjectButton() -> UIBarButtonItem {
        let item = UIBarButtonItem(title: "New Project", image: AppIcon.plus.systemImage, primaryAction: UIAction { [weak self] _ in
            self?.showNewProject()
        })
        item.accessibilityLabel = "New Project"
        return item
    }

    func showNewProject() {
        let presenter = splitViewController ?? self
        guard presenter.presentedViewController == nil else { return }
        let form = NewProjectViewController(app: app, server: app.servers.first { $0.isConnected }) { [weak self] server, project in
            self?.awaitedProject = (server, project.id)
            self?.setNeedsUpdateProperties()
        }
        presenter.presentProjectSheet(form)
    }

    /// Opens the project just made here. Its tab appears once the Mac starts its
    /// coordinator, which can be after the Mac says the project exists.
    func openAwaitedProject() {
        guard let awaited = awaitedProject, let tab = awaited.server.projectTab(awaited.project),
              let card = awaited.server.cards.first(where: { $0.id == tab }) else { return }
        awaitedProject = nil
        // After this update pass, as opening changes what the list shows.
        DispatchQueue.main.async { [weak self] in self?.open(card, on: awaited.server) }
    }

    /// What the empty Projects list offers: New Project.
    func noProjectsConfiguration() -> UIContentUnavailableConfiguration {
        var value = UIContentUnavailableConfiguration.empty()
        value.image = Scope.projects.image
        value.text = "No Projects"
        value.secondaryText = "A project plans work with a coordinator agent and the threads it starts."
        var button = UIButton.Configuration.prominentGlass()
        button.title = "New Project"
        value.button = button
        value.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.showNewProject() }
        return value
    }

    /// A project card's menu: its threads, a new thread and its info, as the
    /// desktop's project panels offer them.
    func projectContextMenu(_ card: TabCard, on server: ServerModel) -> UIContextMenuConfiguration {
        let project = card.repository.id
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Threads", image: AppIcon.conversation.systemImage) { _ in
                    self?.showThreads(project, card: card, on: server)
                },
                UIAction(title: "New Thread", image: AppIcon.conversationAdd.systemImage) { _ in
                    self?.showNewThread(project, card: card, on: server)
                },
                UIAction(title: "Project Info", image: AppIcon.info.systemImage) { _ in
                    self?.presentProjectSheet(ProjectInfoViewController(server: server, project: project))
                },
            ])
        })
    }

    private func showThreads(_ project: ProjectId, card: TabCard, on server: ServerModel) {
        let threads = ProjectThreadsViewController(server: server, project: project) { [weak self] thread in
            self?.openThread(thread.id, provider: thread.provider, card: card, on: server)
        }
        presentProjectSheet(threads, detents: [.medium(), .large()])
    }

    private func showNewThread(_ project: ProjectId, card: TabCard, on server: ServerModel) {
        let form = NewThreadViewController(server: server, project: project) { [weak self] snapshot in
            self?.dismiss(animated: true)
            self?.openThread(snapshot.session, provider: snapshot.provider, card: card, on: server)
        }
        presentProjectSheet(form)
    }

    /// Opens the project's tab, then the thread beside its coordinator.
    private func openThread(_ session: SessionId, provider: AgentChatProvider, card: TabCard, on server: ServerModel) {
        open(card, on: server)
        let shown = (splitViewController?.viewController(for: .secondary) as? UINavigationController)?
            .viewControllers.first as? TabViewController
        guard let shown, shown.server === server, shown.tabId == card.id else { return }
        shown.openThread(session, provider: provider)
    }
}
