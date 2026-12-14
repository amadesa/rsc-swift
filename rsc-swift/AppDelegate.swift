import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        #if DEBUG
        ConnectionLog.shared.start()
        #endif

        GameClient.registerDefaults()

        // before anything else, as iOS may have started the app in the
        // background for a message from the watch
        PhoneWatchSync.shared.activate()

        // iOS 13 and later create the window in SceneDelegate
        if #available(iOS 13.0, *) {
            return true
        }

        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = GameViewController()
        window.makeKeyAndVisible()
        self.window = window

        return true
    }
}
