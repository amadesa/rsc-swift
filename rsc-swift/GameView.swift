import UIKit

/// Displays the game and forwards touches and on-screen keyboard input to it.
final class GameView: UIView {
    private let display = makeFrameDisplay()
    private let inputPreview = InputPreviewBar()
    // separate fields so only the game's password box offers password
    // AutoFill (see KeyboardProxyField)
    private let textProxy = KeyboardProxyField(isPassword: false)
    private let passwordProxy = KeyboardProxyField(isPassword: true)
    private var activeProxy: KeyboardProxyField?
    private let worldList = WorldListScroller()

    /// True while the game has a text field focused.
    private(set) var isTyping = false

    /// Stops drawing, e.g. while the app is in the background.
    var isPaused: Bool {
        get { display.isPaused }
        set { display.isPaused = newValue }
    }

    init() {
        super.init(frame: .zero)

        backgroundColor = .black
        isMultipleTouchEnabled = true

        // touches land on this view; the display only draws
        display.frame = bounds
        display.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(display)

        inputPreview.onDone = { [weak self] in self?.stopTyping() }

        textProxy.delegate = self
        passwordProxy.delegate = self
        addSubview(textProxy)

        worldList.isHidden = true
        addSubview(worldList)

        if #available(iOS 13.4, *) {
            addPointerGestures()
        }

        if #available(iOS 12.1, *) {
            let pencil = UIPencilInteraction()
            pencil.delegate = self
            addInteraction(pencil)
        }
    }

    /// Shows the native scrolling over the Worlds screen's list while it's
    /// up. Called a few times a second.
    func updateWorldList(_ state: RscLoginState, isLoggedIn: Bool) {
        let isShowing = state.ready != 0 && !isLoggedIn
            && state.screen == RSC_LOGIN_SCREEN_WORLDS.rawValue && state.options_open == 0
            && state.world_list_height > 0 && state.frame_width > 0 && state.frame_height > 0

        worldList.isHidden = !isShowing
        if isShowing {
            worldList.update(state, in: bounds.size)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Touch

    private func send(_ touches: Set<UITouch>, phase: RscTouchPhase) {
        guard bounds.width > 0, bounds.height > 0 else { return }

        for touch in touches {
            if touch.type == .pencil {
                lastPencilPoint = touch.location(in: self)
            }

            // a trackpad or mouse clicks like a desktop mouse instead
            if #available(iOS 13.4, *), touch.type == .indirectPointer {
                sendPointer(touch, phase: phase)
                continue
            }

            let point = touch.location(in: self)
            // a UITouch object is stable for the lifetime of the touch
            let finger = Int(bitPattern: Unmanaged.passUnretained(touch).toOpaque())

            rsc_touch(
                phase, finger,
                Float(point.x / bounds.width), Float(point.y / bounds.height))
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if #available(iOS 13.4, *) {
            pointerButton = Self.button(for: event?.buttonMask ?? .primary,
                                        modifiers: event?.modifierFlags ?? [])
        }
        send(touches, phase: RSC_TOUCH_DOWN)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        send(touches, phase: RSC_TOUCH_MOVE)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        send(touches, phase: RSC_TOUCH_UP)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        send(touches, phase: RSC_TOUCH_UP)
    }

    // MARK: - Trackpad and mouse

    /// The button held for the current pointer click: 1 left, 2 middle, 3
    /// right, as the game numbers them.
    private var pointerButton: Int32 = 1
    /// Two-finger scrolling not yet worth a whole wheel step, in points.
    private var scrollRemainder: CGFloat = 0
    private var pinchStart: CGFloat = 1
    /// Where the Apple Pencil last touched or hovered, for its double tap
    /// and squeeze.
    fileprivate var lastPencilPoint: CGPoint?

    private func normalized(_ point: CGPoint) -> (Float, Float) {
        (Float(point.x / bounds.width), Float(point.y / bounds.height))
    }

    @available(iOS 13.4, *)
    private static func button(for mask: UIEvent.ButtonMask,
                               modifiers: UIKeyModifierFlags) -> Int32 {
        if mask.contains(.secondary) { return 3 }
        if mask.contains(UIEvent.ButtonMask.button(3)) { return 2 }
        // Control-click, as on a Mac
        if modifiers.contains(.control) { return 3 }
        return 1
    }

    @available(iOS 13.4, *)
    private func sendPointer(_ touch: UITouch, phase: RscTouchPhase) {
        let (x, y) = normalized(touch.location(in: self))

        switch phase {
        case RSC_TOUCH_DOWN:
            rsc_mouse_move(x, y)
            rsc_mouse_button(pointerButton, 1, x, y)
        case RSC_TOUCH_MOVE:
            rsc_mouse_move(x, y)
        default:
            rsc_mouse_button(pointerButton, 0, x, y)
        }
    }

    @available(iOS 13.4, *)
    private func addPointerGestures() {
        // hover: the game shows what a click would do, and highlights menus
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        addGestureRecognizer(hover)

        // two-finger trackpad scrolling and mouse wheels, but never fingers
        // on the screen, which the game handles itself
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.maximumNumberOfTouches = 0
        scroll.cancelsTouchesInView = false
        addGestureRecognizer(scroll)

        // trackpad pinch; finger pinches already reach the game as touches
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        pinch.cancelsTouchesInView = false
        addGestureRecognizer(pinch)
    }

    @objc private func hovered(_ hover: UIGestureRecognizer) {
        guard bounds.width > 0, bounds.height > 0,
              hover.state == .began || hover.state == .changed else { return }

        let point = hover.location(in: self)
        // zOffset needs the iOS 16.1 SDK, which the iOS 10 build lacks
        #if compiler(>=5.7.1)
        if #available(iOS 16.1, *), let hover = hover as? UIHoverGestureRecognizer,
           hover.zOffset > 0 {
            // only the Apple Pencil hovers above the screen
            lastPencilPoint = point
        }
        #endif

        let (x, y) = normalized(point)
        rsc_mouse_move(x, y)
    }

    /// The Apple Pencil's double tap or squeeze opens the menu (a right
    /// click) where it last touched or hovered, like a long press there.
    fileprivate func pencilMenu() {
        guard let point = lastPencilPoint, bounds.width > 0, bounds.height > 0 else { return }

        let (x, y) = normalized(point)
        rsc_mouse_move(x, y)
        rsc_mouse_button(3, 1, x, y)
        rsc_mouse_button(3, 0, x, y)
    }

    /// A wheel step for every 16 points scrolled: zooms the camera in the
    /// world, and scrolls chat, lists and the bank.
    @objc private func scrolled(_ scroll: UIPanGestureRecognizer) {
        guard bounds.width > 0, bounds.height > 0 else { return }

        switch scroll.state {
        case .began:
            scrollRemainder = 0
        case .changed:
            scrollRemainder += scroll.translation(in: self).y
            scroll.setTranslation(.zero, in: self)

            let steps = Int(scrollRemainder / 16)
            if steps != 0 {
                scrollRemainder -= CGFloat(steps) * 16
                let (x, y) = normalized(scroll.location(in: self))
                // content following the fingers down means moving up
                rsc_mouse_wheel(Int32(-steps), x, y)
            }
        default:
            break
        }
    }

    /// Pinching in zooms out, as with fingers on the screen.
    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        guard bounds.width > 0, bounds.height > 0 else { return }

        switch pinch.state {
        case .began:
            pinchStart = pinch.scale
        case .changed:
            let steps = Int((pinch.scale - pinchStart) / 0.08)
            if steps != 0 {
                pinchStart += CGFloat(steps) * 0.08
                let (x, y) = normalized(pinch.location(in: self))
                rsc_mouse_wheel(Int32(-steps), x, y)
            }
        default:
            break
        }
    }

    // MARK: - Keyboard

    func startTyping(text: String, isPassword: Bool) {
        isTyping = true

        let proxy = isPassword ? passwordProxy : textProxy

        // the password field is only in the view while it's used: iOS treats
        // other text fields near a password field as username fields and
        // offers saved passwords on them too
        if proxy.superview == nil {
            addSubview(proxy)
        }

        // mirror the game's field so the keyboard has something to delete
        proxy.text = text
        inputPreview.set(text: text, isPassword: isPassword)

        if activeProxy !== proxy {
            // the accessory bar can only belong to one field at a time
            activeProxy?.inputAccessoryView = nil
            proxy.inputAccessoryView = inputPreview
            activeProxy = proxy
        }

        if proxy.isFirstResponder {
            proxy.reloadInputViews()
        } else {
            proxy.becomeFirstResponder()
        }

        if !isPassword {
            passwordProxy.removeFromSuperview()
        }
    }

    func stopTyping() {
        isTyping = false
        activeProxy?.resignFirstResponder()
        passwordProxy.removeFromSuperview()
    }
}

/// Makes the Worlds screen's list scroll like any iOS list: momentum,
/// rubber-banding, flicking. The game still draws it in its own font and
/// colours (worldlist_draw_scrolling); this transparent scroll view over it
/// only tracks the finger and tells the game how far it has scrolled, and
/// turns taps into choosing a world.
private final class WorldListScroller: UIScrollView, UIScrollViewDelegate {
    /// frame pixels to points
    private var scale: CGFloat = 1
    private var rowHeight: CGFloat = 18
    private var count = 0
    private var selected = -1
    /// the frame position and size of the list, to notice a rebuilt layout
    private var layout: [Int32] = []

    init() {
        super.init(frame: .zero)

        backgroundColor = .clear
        showsVerticalScrollIndicator = false // the game draws its own
        showsHorizontalScrollIndicator = false
        alwaysBounceVertical = true
        delegate = self
        if #available(iOS 11.0, *) {
            contentInsetAdjustmentBehavior = .never
        }

        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(_ state: RscLoginState, in viewSize: CGSize) {
        let newLayout = [state.frame_width, state.frame_height, state.world_list_x,
                         state.world_list_y, state.world_list_width, state.world_list_height]

        if newLayout != layout || Int(state.world_count) != count {
            layout = newLayout
            scale = viewSize.width / CGFloat(state.frame_width)
            rowHeight = CGFloat(state.world_list_row_height)
            count = Int(state.world_count)

            frame = CGRect(
                x: CGFloat(state.world_list_x) * scale, y: CGFloat(state.world_list_y) * scale,
                width: CGFloat(state.world_list_width) * scale,
                height: CGFloat(state.world_list_height) * scale)
            contentSize = CGSize(width: frame.width, height: CGFloat(count) * rowHeight * scale)

            // keep the offset in range, e.g. after removing a world
            let maxOffset = max(0, contentSize.height - frame.height)
            if contentOffset.y > maxOffset {
                contentOffset.y = maxOffset
            }
        }

        // bring a newly selected world (just added, or restored) into view
        let newSelected = Int(state.world_selected)
        if newSelected != selected {
            selected = newSelected
            if selected >= 0 && !isTracking && !isDecelerating {
                let row = CGRect(x: 0, y: CGFloat(selected) * rowHeight * scale,
                                 width: frame.width, height: rowHeight * scale)
                scrollRectToVisible(row, animated: true)
            }
        }

        sendOffset()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        sendOffset()
    }

    private func sendOffset() {
        rsc_set_world_list_scroll(Float(contentOffset.y / scale))
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: self) // in content, so offset included
        let scrollbarWidth = 14 * scale

        // the game's scrollbar arrows step a row, as they always did
        if contentSize.height > bounds.height && point.x > bounds.width - scrollbarWidth {
            let y = point.y - contentOffset.y
            let step = rowHeight * scale
            let maxOffset = contentSize.height - bounds.height
            if y < 12 * scale {
                setContentOffset(CGPoint(x: 0, y: max(0, contentOffset.y - step)), animated: true)
            } else if y > bounds.height - 12 * scale {
                setContentOffset(CGPoint(x: 0, y: min(maxOffset, contentOffset.y + step)), animated: true)
            }
            return
        }

        let row = Int(point.y / (rowHeight * scale))
        if row >= 0 && row < count {
            rsc_choose_world(Int32(row))
        }
    }

    // touches here are the list's alone; without these UIView would pass
    // them on to the game view as taps on the game
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {}
}

/// The on-screen keyboard types into this invisible text field rather than
/// into the game view directly, so it behaves like any other text field:
/// holding delete repeats (and speeds up to whole words) and paste works.
/// Every edit is forwarded to the game as backspaces and characters.
///
/// Password AutoFill remembers a field once it has been secure, so a single
/// field toggled between the login password and chat kept offering saved
/// passwords in chat. The password box gets its own field instead.
private final class KeyboardProxyField: UITextField {
    init(isPassword: Bool) {
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1))

        isSecureTextEntry = isPassword
        // only the password box offers password AutoFill (iOS 11+)
        if #available(iOS 11.0, *) {
            textContentType = isPassword ? .password : nil
        }

        // must stay visible and interactive to become first responder, so
        // make it nearly transparent and let touches fall through instead
        alpha = 0.01

        // the client only understands ASCII and must see each keystroke as
        // typed, so turn off every kind of autocorrection
        keyboardType = .asciiCapable
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        if #available(iOS 11.0, *) {
            smartQuotesType = .no
            smartDashesType = .no
            smartInsertDeleteType = .no
        }
        returnKeyType = .done

        accessibilityIdentifier = isPassword ? "passwordProxy" : "keyboardProxy"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // touches belong to the game view underneath
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        false
    }

    // the game only edits at the end of its field, so keep the caret there
    override func closestPosition(to point: CGPoint) -> UITextPosition? {
        endOfDocument
    }

    override func caretRect(for position: UITextPosition) -> CGRect { .zero }
}

extension GameView: UITextFieldDelegate {
    func textField(
        _ textField: UITextField, shouldChangeCharactersIn range: NSRange,
        replacementString string: String
    ) -> Bool {
        let current = (textField.text ?? "") as NSString

        // edits away from the end can't be mirrored by backspacing
        guard range.location + range.length == current.length else { return false }

        let ascii = String(string.unicodeScalars.filter { $0.isASCII && $0.value >= 32 }
            .map(Character.init))

        if !string.isEmpty && ascii.isEmpty {
            return false
        }

        for _ in 0..<range.length {
            rsc_key(RSC_KEY_BACKSPACE)
        }

        if !ascii.isEmpty {
            rsc_text(ascii)
        }

        let updated = current.replacingCharacters(
            in: NSRange(location: range.location, length: range.length), with: ascii)
        textField.text = updated
        inputPreview.set(text: updated, isPassword: textField.isSecureTextEntry)

        // we applied the (filtered) change ourselves
        return false
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        rsc_key(RSC_KEY_ENTER)
        textField.text = ""
        stopTyping()
        return false
    }
}

/// Sits above the keyboard and echoes what is being typed, since the
/// keyboard usually covers the game's own text field.
final class InputPreviewBar: UIView {
    var onDone: (() -> Void)?

    private let label = UILabel()
    private var text = ""
    private var isPassword = false

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 44))

        autoresizingMask = .flexibleWidth
        backgroundColor = UIColor(white: 0.1, alpha: 0.95)

        if #available(iOS 13.0, *) {
            label.font = .monospacedSystemFont(ofSize: 17, weight: .medium)
        } else {
            label.font = UIFont(name: "Menlo", size: 17)
        }
        label.textColor = .white
        label.lineBreakMode = .byTruncatingHead

        let done = UIButton(type: .system)
        done.setTitle("Done", for: .normal)
        done.titleLabel?.font = .boldSystemFont(ofSize: 17)
        done.addTarget(self, action: #selector(donePressed), for: .touchUpInside)

        for view in [label, done] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }

        done.setContentHuggingPriority(.required, for: .horizontal)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: safeEdges.leading, constant: 16),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            done.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 12),
            done.trailingAnchor.constraint(equalTo: safeEdges.trailing, constant: -16),
            done.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func donePressed() {
        onDone?()
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 44)
    }

    func set(text: String, isPassword: Bool) {
        self.text = text
        self.isPassword = isPassword
        render()
    }

    private func render() {
        let shown = isPassword ? String(repeating: "•", count: text.count) : text
        label.text = shown + "▏"
    }
}

/// The edges to keep content within: the safe area on iOS 11 and later, and
/// the view's own edges before that (those devices have no notch or home
/// indicator to avoid).
struct SafeEdges {
    let leading: NSLayoutXAxisAnchor
    let trailing: NSLayoutXAxisAnchor
    let top: NSLayoutYAxisAnchor
    let bottom: NSLayoutYAxisAnchor
}

extension UIView {
    var safeEdges: SafeEdges {
        if #available(iOS 11.0, *) {
            let guide = safeAreaLayoutGuide
            return SafeEdges(
                leading: guide.leadingAnchor, trailing: guide.trailingAnchor,
                top: guide.topAnchor, bottom: guide.bottomAnchor)
        }

        return SafeEdges(
            leading: leadingAnchor, trailing: trailingAnchor,
            top: topAnchor, bottom: bottomAnchor)
    }
}

@available(iOS 12.1, *)
extension GameView: UIPencilInteractionDelegate {
    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        // unless the user chose for double tap to do nothing
        guard UIPencilInteraction.preferredTapAction != .ignore else { return }
        pencilMenu()
    }

    #if compiler(>=5.10)
    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction,
                           didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended,
              UIPencilInteraction.preferredSqueezeAction != .ignore else { return }

        if let pose = squeeze.hoverPose {
            lastPencilPoint = pose.location
        }
        pencilMenu()
    }
    #endif
}
