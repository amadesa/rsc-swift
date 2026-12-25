import GameController
import UIKit

final class GameViewController: UIViewController {
    private let gameView = GameView()
    private var gameSize: (width: Int, height: Int)?
    private var safeInsets: [Int] = []
    private var loginStateTimer: Timer?
    private var isDesktopLayout = false
    private lazy var addWorld = AddWorldController(presenter: self) { world in
        GameClient.shared.add(world)
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .black

        gameView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(gameView)

        // the 3D view fills the screen, into the corners and around the
        // Dynamic Island; the game keeps its controls clear of them
        // (rsc_set_safe_insets)
        NSLayoutConstraint.activate([
            gameView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            gameView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            gameView.topAnchor.constraint(equalTo: view.topAnchor),
            gameView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        GameClient.shared.onKeyboardRequest = { [weak self] text, isPassword in
            self?.gameView.startTyping(text: text, isPassword: isPassword)
        }

        GameClient.shared.onHideKeyboard = { [weak self] in
            self?.gameView.stopTyping()
        }

        GameClient.shared.onWorldRequest = { [weak self] in
            self?.addWorld.present()
        }

        GameClient.shared.onRemoveWorldRequest = { [weak self] index, name in
            self?.editWorld(at: index, name: name)
        }

        GameClient.shared.onRegister = { [weak self] name, url in
            self?.register(worldName: name, url: url)
        }

        GameClient.shared.onAccountsRequest = { [weak self] in
            guard let self = self, self.presentedViewController == nil else { return }
            AccountsController.present(from: self) { account in
                GameClient.shared.logIn(account)
            }
        }

        GameClient.shared.onRelayProblem = { [weak self] steps in
            self?.showRelayProblem(steps)
        }

        // the Worlds screen's list scrolls natively (GameView)
        loginStateTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self, GameClient.shared.isStarted else { return }
            var state = RscLoginState()
            rsc_get_login_state(&state)
            self.gameView.updateWorldList(state, isLoggedIn: GameClient.shared.isLoggedIn)
        }

        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(didEnterBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(
            self, selector: #selector(willEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil)

        // Settings > RSC: interface size and desktop layout
        center.addObserver(
            self, selector: #selector(settingsChanged),
            name: UserDefaults.didChangeNotification, object: nil)

        if #available(iOS 14.0, *) {
            center.addObserver(
                self, selector: #selector(settingsChanged),
                name: .GCMouseDidConnect, object: nil)
            center.addObserver(
                self, selector: #selector(settingsChanged),
                name: .GCMouseDidDisconnect, object: nil)
        }

        if #available(iOS 11.0, *) {
            center.addObserver(
                self, selector: #selector(thermalStateChanged),
                name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        }

        updateDesktopLayout()
        thermalStateChanged()
    }

    // MARK: - Settings, mouse and heat

    static let interfaceSizeKey = "interface_size"
    static let desktopLayoutKey = "desktop_layout_with_mouse"

    /// How many game pixels fit across the window's short side, once it's
    /// big enough: 400 is the standard size; fewer make the interface
    /// larger, more show more of the world (and are more for the device to
    /// draw). Phones are already at about one game pixel per point.
    static var interfaceSize: CGFloat {
        let size = UserDefaults.standard.integer(forKey: interfaceSizeKey)
        return CGFloat(min(max(size == 0 ? 400 : size, 250), 800))
    }

    @objc private func settingsChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.view.setNeedsLayout()
            self?.updateDesktopLayout()
        }
    }

    /// The game's desktop layout while a mouse or trackpad is connected, if
    /// Settings > RSC allows it. Off by default: the touch layout works
    /// with a pointer too, and doesn't change when one connects.
    private func updateDesktopLayout() {
        var hasMouse = false
        if #available(iOS 14.0, *) {
            hasMouse = GCMouse.current != nil
        }

        let isDesktop = hasMouse && UserDefaults.standard.bool(forKey: Self.desktopLayoutKey)
        guard isDesktop != isDesktopLayout else { return }

        isDesktopLayout = isDesktop
        rsc_set_desktop_layout(isDesktop ? 1 : 0)
    }

    /// Draw half as often while the device is hot, before iOS slows it down.
    @objc private func thermalStateChanged() {
        guard #available(iOS 11.0, *) else { return }

        DispatchQueue.main.async {
            let state = ProcessInfo.processInfo.thermalState
            rsc_set_reduced_frame_rate(state == .serious || state == .critical ? 1 : 0)
        }
    }

    @objc private func didEnterBackground() {
        // iOS doesn't allow GPU work from the background
        gameView.isPaused = true
        GameClient.shared.enterBackground()
    }

    @objc private func willEnterForeground() {
        GameClient.shared.enterForeground()
        gameView.isPaused = false

        // apply any size change that was skipped while in the background
        view.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        let size = Self.gameSize(for: gameView.bounds.size)
        guard size.width > 0, size.height > 0 else { return }

        // while switching apps iOS lays the app out at other sizes for its
        // snapshots. resizing the game rebuilds its screens, so ignore those
        // and catch up when the app comes back
        if GameClient.shared.isStarted,
           UIApplication.shared.applicationState == .background {
            return
        }

        // the same while a window is being dragged to a new size (iPadOS 26
        // and later): the last frame is letterboxed meanwhile, and
        // SceneDelegate lays out again when the drag ends
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), GameClient.shared.isStarted,
           view.window?.windowScene?.effectiveGeometry.isInteractivelyResizing == true {
            return
        }
        #endif

        // the safe area in game pixels, rounded out so nothing is under it.
        // changing them lays the controls out again, like a resize
        let insets = Self.safeInsets(of: view, gameWidth: size.width)
        if insets != safeInsets {
            safeInsets = insets
            rsc_set_safe_insets(Int32(insets[0]), Int32(insets[1]), Int32(insets[2]),
                                Int32(insets[3]), Int32(insets[4]))
        }

        if let gameSize = gameSize, gameSize == size { return }
        gameSize = size

        if GameClient.shared.isStarted {
            GameClient.shared.resize(width: size.width, height: size.height)
        } else {
            GameClient.shared.start(width: size.width, height: size.height)
        }
    }

    /// What's wrong with the connection through rsc-relay, link by link.
    private func showRelayProblem(_ steps: [RelayCheck.Step]) {
        // the game retries logins on its own; one report is enough
        guard presentedViewController == nil else { return }

        let alert = UIAlertController(
            title: "Can't connect through the relay",
            message: "\n" + RelayCheck.report(steps), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))

        present(alert, animated: true)
    }

    /// "Edit" on the world list: the world's protocol, or removing it.
    private func editWorld(at index: Int, name: String) {
        let client = GameClient.shared
        let automatic = client.automaticProtocol(at: index)
        let chosen = client.worldProtocol(at: index)

        // a 2001 world has only its own protocol
        let message = automatic == 0
            ? nil
            : "Protocol: 235 is what RSCPlus speaks, and shows the echo of global chat. "
                + "203 is the older one. Automatic uses 235 for RSC Preservation and 203 elsewhere."

        let sheet = UIAlertController(title: name, message: message, preferredStyle: .actionSheet)

        if automatic != 0 {
            let options: [(String, Int)] = [
                ("Automatic (now \(automatic))", 0),
                ("Protocol 235", 235),
                ("Protocol 203", 203),
            ]

            for (title, value) in options {
                sheet.addAction(UIAlertAction(
                    title: value == chosen ? "✓ " + title : title, style: .default
                ) { _ in
                    client.setWorldProtocol(value, at: index)
                })
            }
        }

        if client.worldCount > 1 {
            sheet.addAction(UIAlertAction(title: "Remove world", style: .destructive) { [weak self] _ in
                self?.editWorld(at: index, name: name)
            })
        }

        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))

        // iPad shows action sheets as popovers
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }

        present(sheet, animated: true)
    }

    private func confirmRemoveWorld(at index: Int, name: String) {
        let alert = UIAlertController(
            title: "Remove \(name)?",
            message: "You can add it again later with \"Add world\".",
            preferredStyle: .alert)

        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Remove", style: .destructive) { _ in
            GameClient.shared.removeWorld(at: index)
        })

        present(alert, animated: true)
    }

    private func register(worldName: String, url: URL?) {
        if let url = url {
            UIApplication.shared.open(url)
            return
        }

        let alert = UIAlertController(
            title: "No registration page",
            message: "\(worldName) doesn't have a registration link. Create an account on the server's website, then tap Login. You can set a link when adding a world.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    /// The game renders at roughly one game pixel per point on phones, the
    /// same density as the web client in a mobile browser. Larger screens
    /// are scaled up so the fixed-size interface stays readable. Windows
    /// smaller than the game's interface (Slide Over, a quarter of an iPad,
    /// a short Stage Manager window) get more game pixels than points, so
    /// the game shrinks to fit instead of cutting off its message boxes and
    /// tab icons: it needs at least 320 across and the original 346 down.
    static func gameSize(for viewSize: CGSize) -> (width: Int, height: Int) {
        guard viewSize.width > 0, viewSize.height > 0 else { return (0, 0) }

        let shortSide = min(viewSize.width, viewSize.height)
        let scale = min(max(1, shortSide / interfaceSize),
                        viewSize.width / 320, viewSize.height / 346)

        return (Int((viewSize.width / scale).rounded()),
                Int((viewSize.height / scale).rounded()))
    }

    /// The view's safe area insets (top, left, bottom, right) and the
    /// screen's corner radius, in game pixels. None before iOS 11, which has
    /// no notch or home indicator.
    static func safeInsets(of view: UIView, gameWidth: Int) -> [Int] {
        guard #available(iOS 11.0, *), view.bounds.width > 0, gameWidth > 0 else {
            return [0, 0, 0, 0, 0]
        }

        let pixelsPerPoint = CGFloat(gameWidth) / view.bounds.width
        var insets = view.safeAreaInsets

        // in an iPadOS 26 window, keep the top row of the game (the chat
        // tabs) below the window's close/resize buttons
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            insets = view.edgeInsets(for: .safeArea(cornerAdaptation: .vertical))
        }
        #endif

        let radius = insets.bottom > 0 ? screenCornerRadius(view.window?.screen ?? UIScreen.main) : 0
        return [insets.top, insets.left, insets.bottom, insets.right, radius]
            .map { Int(($0 * pixelsPerPoint).rounded(.up)) }
    }

    /// How round the screen's corners are, in points, for keeping the
    /// status bars inside them. iOS only says privately; if it won't, the
    /// roundest iPhone's (the Pro Max models), which keeps them inside on
    /// any screen with a home indicator.
    private static func screenCornerRadius(_ screen: UIScreen) -> CGFloat {
        let key = "_displayCornerRadius"
        if screen.responds(to: NSSelectorFromString(key)),
           let radius = screen.value(forKey: key) as? CGFloat, radius > 0 {
            return radius
        }
        return 62
    }

    @available(iOS 11.0, *)
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        view.setNeedsLayout()
    }

    override var prefersStatusBarHidden: Bool { true }
    @available(iOS 11.0, *)
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    @available(iOS 11.0, *)
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }

    // MARK: - Menu bar and Command shortcuts

    private static let tabs: [(title: String, key: String)] = [
        ("Inventory", "1"), ("Map", "2"), ("Stats", "3"),
        ("Magic and Prayer", "4"), ("Friends", "5"), ("Options", "6"),
    ]

    @available(iOS 13.0, *)
    static var gameMenu: UIMenu {
        let tabCommands = tabs.enumerated().map { index, tab in
            UIKeyCommand(title: tab.title, action: #selector(GameViewController.toggleTab(_:)),
                         input: tab.key, modifierFlags: .command,
                         propertyList: index + 1)
        }

        // iPad keyboards often have no Escape key
        let close = UIKeyCommand(title: "Close", action: #selector(GameViewController.closePanel(_:)),
                                 input: ".", modifierFlags: .command)

        return UIMenu(title: "Game", identifier: UIMenu.Identifier("rsc.game"), children: [
            UIMenu(title: "", options: .displayInline, children: tabCommands),
            UIMenu(title: "", options: .displayInline, children: [close]),
        ])
    }

    /// Opens a tab, or closes it if it's already open, like tapping its icon.
    @available(iOS 13.0, *)
    @objc private func toggleTab(_ command: UICommand) {
        guard let tab = command.propertyList as? Int else { return }

        var status = RscStatus()
        rsc_get_status(&status)
        guard status.logged_in != 0 else { return }

        rsc_show_ui_tab(Int32(status.ui_tab == tab ? 0 : tab))
    }

    @available(iOS 13.0, *)
    @objc private func closePanel(_ command: UICommand) {
        rsc_show_ui_tab(0)
        rsc_key(RSC_KEY_ESCAPE)
    }

    // MARK: - Hardware keyboard

    override var canBecomeFirstResponder: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    @available(iOS 13.4, *)
    private static func specialKey(_ usage: UIKeyboardHIDUsage) -> RscKey? {
        switch usage {
        case .keyboardLeftArrow: return RSC_KEY_LEFT
        case .keyboardRightArrow: return RSC_KEY_RIGHT
        case .keyboardUpArrow: return RSC_KEY_UP
        case .keyboardDownArrow: return RSC_KEY_DOWN
        case .keyboardPageUp: return RSC_KEY_PAGE_UP
        case .keyboardPageDown: return RSC_KEY_PAGE_DOWN
        case .keyboardHome: return RSC_KEY_HOME
        case .keyboardF1: return RSC_KEY_F1
        case .keyboardEscape: return RSC_KEY_ESCAPE
        default: return nil
        }
    }

    /// Keys that the software keyboard path already delivers while typing.
    @available(iOS 13.4, *)
    private static func textKey(_ usage: UIKeyboardHIDUsage) -> RscKey? {
        switch usage {
        case .keyboardReturnOrEnter, .keypadEnter: return RSC_KEY_ENTER
        case .keyboardDeleteOrBackspace: return RSC_KEY_BACKSPACE
        case .keyboardTab: return RSC_KEY_TAB
        default: return nil
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard #available(iOS 13.4, *) else {
            super.pressesBegan(presses, with: event)
            return
        }

        var handled = false

        for press in presses {
            guard let key = press.key, !key.modifierFlags.contains(.command) else { continue }

            if let special = Self.specialKey(key.keyCode) {
                rsc_key_down(Int32(special.rawValue))
                handled = true
            } else if gameView.isTyping {
                // characters arrive through GameView's UIKeyInput instead
                continue
            } else if let textKey = Self.textKey(key.keyCode) {
                rsc_key_down(Int32(textKey.rawValue))
                handled = true
            } else if !key.characters.isEmpty, key.characters.allSatisfy(\.isASCII) {
                rsc_text(key.characters)
                handled = true
            }
        }

        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard #available(iOS 13.4, *) else {
            super.pressesEnded(presses, with: event)
            return
        }

        var handled = false

        for press in presses {
            guard let key = press.key else { continue }

            if let code = Self.specialKey(key.keyCode) ?? Self.textKey(key.keyCode) {
                rsc_key_up(Int32(code.rawValue))
                handled = true
            }
        }

        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }
}
