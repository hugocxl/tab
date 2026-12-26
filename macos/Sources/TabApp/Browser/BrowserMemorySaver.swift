import AppKit
import TabClient
import WebKit

/// What a hidden page is doing, for deciding whether Memory Saver may unload it.
struct BrowserPageUse: Equatable {
    enum Reason: String, Equatable {
        case visible, blank, loading, media, download, agent, dialog, editedForm, submittedForm, localFile, inspector, picker, notes, fullscreen
        /// Hidden, but not for long enough.
        case recent
    }

    var visible = false
    var blank = false
    var loading = false
    /// Playing audio or video, or using the camera or microphone.
    var media = false
    var downloading = false
    /// An agent's command is running.
    var agentActing = false
    var dialog = false
    /// Something was typed or picked since the page loaded.
    var edited = false
    /// The page answers a form; loading it again would send another request.
    var submitted = false
    var localFile = false
    var inspecting = false
    var picking = false
    /// Notes on the page, or a drawing over it, that no agent has yet.
    var unsentNotes = false
    var fullscreen = false
    /// Seconds awake since the page was last in view, and since an agent last used it.
    var hiddenFor: TimeInterval = 0
    var agentIdleFor: TimeInterval?

    /// Why the page must stay, or `nil` when it may be unloaded.
    func reasonToKeep(idle: TimeInterval) -> Reason? {
        if visible { return .visible }
        if blank { return .blank }
        if loading { return .loading }
        if media { return .media }
        if downloading { return .download }
        if agentActing { return .agent }
        if let agentIdleFor, agentIdleFor < idle { return .agent }
        if dialog { return .dialog }
        if edited { return .editedForm }
        if submitted { return .submittedForm }
        if localFile { return .localFile }
        if inspecting { return .inspector }
        if picking { return .picker }
        if unsentNotes { return .notes }
        if fullscreen { return .fullscreen }
        return hiddenFor < idle ? .recent : nil
    }
}

/// What Memory Saver keeps about a pane's page.
@MainActor
final class BrowserMemoryState {
    /// How long until a page that had to stay is looked at again.
    static let retry: TimeInterval = 15 * 60
    static let handler = "tabEdited"
    static let world = WKContentWorld.world(name: "TabMemorySaver")

    /// Whether the page was unloaded and loads again when next needed.
    var unloaded = false
    /// WebKit's saved history, scroll position and address of an unloaded page.
    var savedPage: Any?
    var edited = false
    var submitted = false
    /// Whether the main frame's next page answers a form.
    var submitting = false
    /// Uptimes, which stop while the Mac sleeps.
    var hiddenSince: TimeInterval?
    var agentUsed: TimeInterval?
    var check: DispatchWorkItem?

    /// Says once per document that the user, or an agent, changed a field.
    static let editScript = WKUserScript(source: """
    addEventListener('input', () => webkit.messageHandlers.\(handler).postMessage(null), { capture: true, once: true, passive: true });
    """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
}

final class BrowserEditHandler: NSObject, WKScriptMessageHandler {
    weak var memory: BrowserMemoryState?

    init(_ memory: BrowserMemoryState) { self.memory = memory }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        memory?.edited = true
    }
}

extension BrowserPaneController {
    /// Whether the page is in a window with no hidden view around it.
    var isInView: Bool { isViewLoaded && view.window != nil && !view.isHiddenOrHasHiddenAncestor }

    func watchEdits(_ configuration: WKWebViewConfiguration) {
        configuration.userContentController.add(BrowserEditHandler(memory), contentWorld: BrowserMemoryState.world,
                                                name: BrowserMemoryState.handler)
        configuration.userContentController.addUserScript(BrowserMemoryState.editScript)
    }

    /// The pane came into view or left it.
    func visibilityChanged() {
        if isInView {
            memory.hiddenSince = nil
            memory.check?.cancel()
            memory.check = nil
            if memory.unloaded { _ = ensureWebView() }
        } else if memory.hiddenSince == nil {
            scheduleMemorySaver()
        }
    }

    /// Starts counting the time out of view, and looks at the page once it is up.
    func scheduleMemorySaver(after delay: TimeInterval? = nil) {
        memory.check?.cancel()
        memory.check = nil
        guard webView != nil, !isInView else { return }
        if memory.hiddenSince == nil { memory.hiddenSince = ProcessInfo.processInfo.systemUptime }
        guard let idle = settings.memorySaverDelay else { return }
        let check = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.saveMemory() }
            }
        }
        memory.check = check
        DispatchQueue.main.asyncAfter(deadline: .now() + (delay ?? idle), execute: check)
    }

    /// Unloads the page when nothing needs it, or looks again later.
    func saveMemory() async {
        guard let idle = settings.memorySaverDelay, let webView, !isInView else { return }
        var use = pageUse
        if use.reasonToKeep(idle: idle) == nil {
            use.media = await webView.requestMediaPlaybackState() == .playing
            // The page may have changed meanwhile.
            guard self.webView === webView else { return }
            let media = use.media
            use = pageUse
            use.media = use.media || media
        }
        switch use.reasonToKeep(idle: idle) {
        case nil: unloadPage()
        case .recent, .agent:
            let left = idle - min(use.hiddenFor, use.agentIdleFor ?? .infinity)
            scheduleMemorySaver(after: max(left, 1))
        default: scheduleMemorySaver(after: BrowserMemoryState.retry)
        }
    }

    var pageUse: BrowserPageUse {
        let now = ProcessInfo.processInfo.systemUptime
        return BrowserPageUse(
            visible: isInView, blank: isBlank, loading: page.loading,
            media: webView.map { $0.cameraCaptureState != .none || $0.microphoneCaptureState != .none } ?? false,
            downloading: !agent.downloadIds.isEmpty, agentActing: agent.acting > 0,
            dialog: agent.dialog != nil || showingAlert, edited: memory.edited, submitted: memory.submitted,
            localFile: fileScope != nil, inspecting: inspectorVisible, picking: annotator.tool != nil,
            unsentNotes: annotator.hasUnsent,
            fullscreen: webView.map { $0.fullscreenState != .notInFullscreen } ?? false,
            hiddenFor: memory.hiddenSince.map { now - $0 } ?? 0, agentIdleFor: memory.agentUsed.map { now - $0 })
    }

    func unloadPage() {
        guard let webView else { return }
        memory.savedPage = webView.interactionState
        tearDownWebView()
        memory.unloaded = true
        memory.check = nil
    }

    /// Loads an unloaded page as it was; false when there is none.
    func restorePage(in webView: WKWebView) -> Bool {
        guard memory.unloaded else { return false }
        let saved = memory.savedPage
        memory.unloaded = false
        memory.savedPage = nil
        guard let saved else { return false }
        webView.interactionState = saved
        return webView.url != nil
    }
}
