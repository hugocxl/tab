import TabCommon
import TabMobileKit
import TabProtocol
import UIKit

/// A project's tab: its coordinator pane and at most one thread beside it, as on
/// the desktop. It takes no new panes, so its bar offers the project's threads
/// and screens instead.
extension TabViewController {
    /// The bar of a project's tab: Threads, and a menu with New Thread, the
    /// project's info and the focused agent pane's own menu.
    func projectBarItems(_ project: ProjectId, in tab: Tab, paneMenu: [UIMenuElement]) -> [UIBarButtonItem] {
        let threads = UIBarButtonItem(image: AppIcon.conversation.systemImage, primaryAction: UIAction { [weak self] _ in
            self?.showThreads(project)
        })
        threads.accessibilityLabel = "Threads"
        var items: [UIMenuElement] = [
            UIAction(title: "New Thread", image: AppIcon.conversationAdd.systemImage) { [weak self] _ in
                self?.showNewThread(project)
            },
            UIAction(title: "Threads", image: AppIcon.conversation.systemImage) { [weak self] _ in
                self?.showThreads(project)
            },
            UIAction(title: "Project Info", image: AppIcon.info.systemImage) { [weak self] _ in
                self?.showProjectInfo(project)
            },
        ]
        if !ProjectPanes(tab, coordinator: server.projects[project]?.coordinatorSession).threads.isEmpty {
            items.append(UIAction(title: "Close Thread", image: UIImage(systemName: "xmark.square")) { [weak self] _ in
                guard let self else { return }
                try? server.closeProjectThread(in: tabId)
            })
        }
        var children: [UIMenuElement] = [UIMenu(options: .displayInline, children: items)]
        if !paneMenu.isEmpty { children.append(UIMenu(options: .displayInline, children: paneMenu)) }
        let menu = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: children))
        menu.accessibilityLabel = "More"
        return [menu, threads]
    }

    /// Shows the thread `session` beside the coordinator, in place of the thread
    /// shown there, and focuses it; one already shown is focused where it is.
    /// The agent pane's `tab-thread://` links open threads here.
    func openThread(_ session: SessionId, provider: AgentChatProvider) {
        do {
            let pane = try server.openProjectThread(session, provider: provider, in: tabId)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            loadViewIfNeeded()
            focus(pane)
        } catch {
            showProjectError("Couldn't Open the Thread", error)
        }
    }

    /// Opens a `tab-thread://` link from a reply: a thread of this tab's
    /// project opens beside its coordinator; any other conversation already
    /// shown in this tab is focused.
    func openLinkedThread(_ session: SessionId, in repository: RepositoryId) {
        guard let (current, tab) = server.tab(tabId) else { return }
        if let shown = tab.panes.first(where: { $0.content.activitySession == session }) {
            focus(shown.id)
            return
        }
        guard current == repository, server.repository(current)?.isProject == true else {
            showProjectError("Couldn't Open the Thread", ProjectLinkError())
            return
        }
        let provider = server.threads(of: current).first { $0.id == session }?.provider ?? .claude
        openThread(session, provider: provider)
    }

    func showThreads(_ project: ProjectId) {
        let threads = ProjectThreadsViewController(server: server, project: project) { [weak self] thread in
            self?.openThread(thread.id, provider: thread.provider)
        }
        presentProjectSheet(threads, detents: [.medium(), .large()])
    }

    func showNewThread(_ project: ProjectId) {
        let form = NewThreadViewController(server: server, project: project) { [weak self] snapshot in
            self?.dismiss(animated: true)
            self?.openThread(snapshot.session, provider: snapshot.provider)
        }
        presentProjectSheet(form)
    }

    func showProjectInfo(_ project: ProjectId) {
        presentProjectSheet(ProjectInfoViewController(server: server, project: project))
    }
}

/// A thread link to a conversation outside this tab's project.
private struct ProjectLinkError: LocalizedError {
    var errorDescription: String? { "That thread belongs to another project. Open it from that project's tab." }
}
