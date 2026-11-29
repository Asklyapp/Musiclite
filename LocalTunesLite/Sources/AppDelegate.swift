import UIKit

@UIApplicationMain
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.tintColor = Theme.accent
        w.rootViewController = RootViewController()
        w.makeKeyAndVisible()
        window = w

        _ = LitePlayer.shared
        Library.shared.refresh()
        PythonResolver.shared.warmUp()
        refreshOnline()
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        Library.shared.refresh()
        refreshOnline()
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        LitePlayer.shared.saveState()
        DiskWriter.shared.flush()
    }

    /// Account, then playlists: both run in the background and tell the screens when they have news.
    private func refreshOnline() {
        DispatchQueue.global(qos: .utility).async {
            AccountStore.shared.refreshProfile()
            SyncEngine.shared.syncNowAsync()
        }
    }
}
