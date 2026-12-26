import AppKit
import TabClient
import TabCore

/// Where a browser's notes can go, and how they get there: into an agent's
/// draft, as a diff's review comments do, for the user to read and send.
extension AppModel {
    public func annotationTargets(for pane: BrowserPaneController) -> [BrowserAnnotationTarget] {
        let browser = PaneId(pane.tabId)
        let targets = state.repositories.flatMap { repository in
            repository.tabs.flatMap { tab -> [BrowserAnnotationTarget] in
                let near = browser.map { tab.layout.contains($0) } ?? false
                return tab.panes.compactMap { candidate in
                    guard case .agent = candidate.content else { return nil }
                    let title = panes.controller(for: candidate.id)?.title ?? candidate.title
                    return BrowserAnnotationTarget(pane: candidate.id.description, title: title.isEmpty ? "Agent" : title,
                                                   place: self.title(of: repository), isNear: near)
                }
            }
        }
        return targets.filter(\.isNear) + targets.filter { !$0.isNear }
    }

    public func canOpenAnnotationAgent(for pane: BrowserPaneController) -> Bool {
        guard let id = PaneId(pane.tabId), let repository = state.paneRepository(id) else { return false }
        return state.repository(repository)?.isProject == false
    }

    public func deliverAnnotations(_ text: String, pictures: [BrowserAnnotationPicture], to target: BrowserAnnotationTarget?,
                            from pane: BrowserPaneController) async throws {
        let destination: PaneId
        if let target {
            guard let id = PaneId(target.pane), state.pane(id) != nil else { throw ModelError("That agent was closed.") }
            destination = id
        } else {
            guard let id = PaneId(pane.tabId), let repository = state.paneRepository(id),
                  let tab = state.repository(repository)?.tabs.first(where: { $0.layout.contains(id) }) else {
                throw ModelError("The browser’s tab was closed.")
            }
            focusPane(id)
            guard let opened = newPane(.agent, in: repository, tab: tab.id) else { throw ModelError("A new agent couldn’t open.") }
            destination = opened
        }
        guard let agent = controller(for: destination) as? AgentPaneController else { throw ModelError("That pane has no agent to write to.") }
        try await agent.addToDraft(text, pictures: pictures)
        focusPane(destination)
    }
}

extension AgentPaneController {
    /// Adds `text` and `pictures` at the end of the draft, all or nothing.
    func addToDraft(_ text: String, pictures: [BrowserAnnotationPicture]) async throws {
        // A pane never shown reads its saved draft first, which would replace this.
        let deadline = Date().addingTimeInterval(10)
        while restoringDraft, !disposed, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        var attachments: [AgentDraftAttachment] = []
        for picture in pictures {
            attachments.append(AgentDraftAttachment(name: picture.name, mimeType: picture.mimeType, data: picture.data,
                                                    thumbnail: await AgentAttachmentImporter.previewImage(data: picture.data, pixels: 160)))
        }
        let composer = surface.composer
        guard !disposed, !restoringDraft, composer.isEditable else { throw ModelError("the conversation can’t take a draft now.") }
        if let reason = attachmentCapacityError(adding: attachments) { throw ModelError(reason) }
        let separator = composer.string.isEmpty ? "" : "\n\n"
        guard composer.string.utf8.count + separator.utf8.count + text.utf8.count <= 256 * 1024 else {
            throw ModelError("they would exceed the draft’s size limit. Send or shorten the draft first.")
        }
        guard attachments.isEmpty || addAttachments(attachments) else { throw ModelError("the pictures don’t fit the draft.") }
        composer.insertText(separator + text, replacementRange: NSRange(location: composer.textStorage?.length ?? 0, length: 0))
        surface.refreshComposer()
        saveDraft(immediate: true)
        updateControls()
    }
}
