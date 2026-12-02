import Network
import TabMobileKit
import UIKit

/// The app as the app target sees it: one model for every window, connected
/// while any window is in the foreground.
@MainActor
public final class TabApplication {
    public static let shared = TabApplication()

    let model = AppModel()
    private let path = NWPathMonitor()
    private var foregroundScenes = 0
    private var lastPath: NWPath.Status?
    /// Bumped whenever the app comes or goes, so only the latest departure lets go of connections.
    private var departure = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    /// How long a departing app keeps its connections to deliver what's on its way.
    static let backgroundGrace: Duration = .seconds(8)

    private init() {
        path.pathUpdateHandler = { [weak self] update in
            Task { @MainActor in self?.networkChanged(update) }
        }
        path.start(queue: .main)
    }

    /// The root view controller for a new window.
    public func makeRoot() -> RootViewController {
        RootViewController(app: model)
    }

    public func sceneEnteredForeground() {
        foregroundScenes += 1
        guard foregroundScenes == 1 else { return }
        // Back before the connections closed: they stay.
        departure += 1
        endBackgroundTask()
        model.resume()
    }

    /// The last window left: a message or change on its way still goes,
    /// within a few seconds of background time, before the connections close.
    public func sceneEnteredBackground() {
        foregroundScenes = max(0, foregroundScenes - 1)
        guard foregroundScenes == 0 else { return }
        departure += 1
        let current = departure
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish sending") { [weak self] in
            MainActor.assumeIsolated { self?.letGo(current) }
        }
        guard backgroundTask != .invalid else {
            letGo(current)
            return
        }
        Task {
            await model.finishWork(timeout: Self.backgroundGrace)
            letGo(current)
        }
    }

    private func letGo(_ departure: Int) {
        guard departure == self.departure else { return }
        self.departure += 1
        model.suspend()
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func networkChanged(_ update: NWPath) {
        defer { lastPath = update.status }
        guard update.status == .satisfied, lastPath != nil else { return }
        model.networkChanged()
    }
}
