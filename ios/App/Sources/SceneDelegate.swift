import TabMobileUI
import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var root: RootViewController?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let root = TabApplication.shared.makeRoot()
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window
        self.root = root
        if let url = options.urlContexts.first?.url { root.open(url) }
        if let item = options.shortcutItem { root.perform(item) }
    }

    /// A Home Screen quick action, chosen while the app runs.
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        root?.perform(shortcutItem)
        completionHandler(true)
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        guard let url = contexts.first?.url else { return }
        root?.open(url)
    }

    /// Leaving the foreground, or showing the app switcher: hide what's on
    /// screen from the snapshot iOS keeps.
    func sceneWillResignActive(_ scene: UIScene) {
        guard let window else { return }
        PrivacyCurtain.cover(window)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        guard let window else { return }
        PrivacyCurtain.uncover(window)
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        TabApplication.shared.sceneEnteredForeground()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        TabApplication.shared.sceneEnteredBackground()
    }
}
