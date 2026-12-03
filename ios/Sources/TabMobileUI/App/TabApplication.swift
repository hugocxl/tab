import Network
import TabMobileKit
import TabProtocol
import UIKit
import UserNotifications

/// The app as the app target sees it: one model for every window, connected
/// while any window is in the foreground.
@MainActor
public final class TabApplication: NSObject {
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
    /// How long a departing app keeps its connections anyway, so a glance at
    /// another app or a locked screen comes back to live ones.
    static let backgroundLinger: Duration = .seconds(20)

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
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
        requestPushNotifications()
    }

    // MARK: Push notifications

    /// Once a Mac is paired, asks to show its agents' notifications and gets
    /// a push token. iOS asks the person only the first time.
    public func requestPushNotifications() {
        guard !model.servers.isEmpty else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            Task { @MainActor in UIApplication.shared.registerForRemoteNotifications() }
        }
    }

    /// iOS registered this device for push notifications.
    public func registeredForPush(token: Data) {
        guard let topic = Bundle.main.bundleIdentifier else { return }
        #if DEBUG
        let sandbox = true
        #else
        let sandbox = false
        #endif
        model.pushRegistrationChanged(PushRegistration(token: token, topic: topic, sandbox: sandbox))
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
            let left = ContinuousClock.now
            await model.finishWork(timeout: Self.backgroundGrace)
            let remaining = Self.backgroundLinger - (ContinuousClock.now - left)
            if remaining > .zero { try? await Task.sleep(for: remaining) }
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

extension TabApplication: UNUserNotificationCenterDelegate {
    /// A tapped notification opens its agent's tab.
    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                                   didReceive response: UNNotificationResponse) async {
        let pending = PendingOpen(userInfo: response.notification.request.content.userInfo)
        await MainActor.run { if let pending { TabApplication.shared.model.pendingOpen = pending } }
    }

    /// The app in front shows its own status; a banner still says which agent needs you.
    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                                   willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
