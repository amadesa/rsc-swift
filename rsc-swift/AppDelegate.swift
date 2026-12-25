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

    /// The Game menu in the iPadOS 26 menu bar, and in the list shown while
    /// holding Command with a hardware keyboard (iPadOS 15 and later).
    @available(iOS 13.0, *)
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }

        // nothing here formats text or opens documents
        builder.remove(menu: .format)
        builder.remove(menu: .newScene)
        if #available(iOS 14.0, *) {
            builder.remove(menu: .openRecent)
        }

        builder.insertChild(GameViewController.gameMenu, atEndOfMenu: .root)
    }
}
