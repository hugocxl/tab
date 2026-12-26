import TabCore

/// A browser pane the user can open again.
struct ClosedBrowser {
    static let limit = 20
    var browser: BrowserPane
    var repository: RepositoryId
}

extension AppModel {
    /// Keeps what a closing browser pane shows, for Reopen Closed Browser.
    func rememberClosedBrowser(_ pane: PaneId) {
        guard let saved = state.browser(pane), let repository = state.paneRepository(pane) else { return }
        let browser = browserProfiles.panes.pane(pane.description)?.state ?? saved
        guard let url = browser.url, !BrowserAddress.isBlank(url) else { return }
        closedBrowsers.append(ClosedBrowser(browser: browser, repository: repository))
        if closedBrowsers.count > ClosedBrowser.limit { closedBrowsers.removeFirst() }
    }

    public var canReopenBrowserPane: Bool { settings.browser.enabled && closedBrowsers.contains { state.repository($0.repository) != nil } }

    /// Opens the browser pane closed last, in its repository: beside the
    /// pane in use when that repository is on screen.
    public func reopenBrowserPane() {
        guard settings.browser.enabled else { return }
        while let closed = closedBrowsers.popLast() {
            guard let repository = state.repository(closed.repository), !repository.isProject else { continue }
            let beside = currentRepository.id == repository.id ? activePane : nil
            guard edit({ state in
                if let beside { try state.splitBrowser(beside, closed.browser, focus: true) }
                else { _ = try state.openBrowser(repository.id, closed.browser, select: true) }
            }) else {
                closedBrowsers.append(closed)
                return
            }
            return focusActiveContent()
        }
    }
}
