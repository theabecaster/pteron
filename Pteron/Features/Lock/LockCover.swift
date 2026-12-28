import GlanceModel
import UIKit

/// Shows `AppLock`'s cover: a window of its own over each of the app's scenes, above sheets,
/// alerts and the keyboard's window (where Compose lives). It goes up and down in the turn it is
/// asked to, without animation, and it changes no layout under it.
///
/// Covered, it only hides: the app is not active, and a quick return must move nothing. Locked,
/// it also takes the keyboard from whoever has it, with the root's keyboard room held
/// (`PadHold`), so no pane is resized, and gives it back when it goes.
///
/// A window that goes to the background alone, while the app stays in front with another, gets its cover
/// too, and loses it as it comes back (`AppLock.isAway`). The app is open then: nothing else changes.
@MainActor
final class LockCover {
    private unowned let model: AppModel
    private var windows: [LockWindow] = []
    /// It is up over the whole app, not only over windows that are away.
    private var up = false
    /// The windows VoiceOver may not read while the cover is up.
    private var quieted: [UIWindow] = []
    private var holding = false
    private var holdsPad = false
    /// The window in use as it locked, which has the keyboard.
    private weak var held: WindowModel?
    /// The app's own text field that had the keyboard, to give it back.
    private weak var field: UIResponder?
    private var keyObserver: NSObjectProtocol?
    private var showObserver: NSObjectProtocol?

    init(model: AppModel) { self.model = model }

    /// Brings the screen in line with the lock.
    func update() {
        guard model.lock.hides else { return lift() }
        up = true
        UIView.performWithoutAnimation {
            model.pool.setKeyBarsHidden(true)
            cover(scenes)
        }
        quiet()
        if model.lock.state == .locked { hold() }
    }

    private var scenes: [UIWindowScene] { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene } }

    /// Covers these scenes and no other.
    private func cover(_ scenes: [UIWindowScene]) {
        for w in windows where !scenes.contains(where: { $0 === w.windowScene }) {
            w.isHidden = true
            w.windowScene = nil
        }
        windows.removeAll { $0.windowScene == nil }
        for scene in scenes where !windows.contains(where: { $0.windowScene === scene }) {
            windows.append(LockWindow(scene: scene, lock: model.lock))
        }
        for w in windows {
            w.overApp = up
            // The status bar over the cover takes its color from the window.
            w.overrideUserInterfaceStyle = model.prefs.theme.isDark ? .dark : .light
            w.screenView.refresh(model.prefs.theme)
            w.isHidden = false
            w.layoutIfNeeded()
        }
    }

    /// Hides the app's windows from VoiceOver.
    private func quiet() {
        for w in scenes.flatMap(\.windows) where !(w is LockWindow) && !w.accessibilityElementsHidden {
            w.accessibilityElementsHidden = true
            quieted.append(w)
        }
    }

    private func hold() {
        guard !holding else { return }
        holding = true
        let front = model.front
        held = front
        let app = front.uiWindow
        if UIResponder.rexCurrentFirstResponder() != nil, front.goTo == nil {
            holdsPad = true
            FitHoldDeferral.set(true, in: app)
            front.palette.padHold.begin()
        }
        model.pool.setLocked(true)
        if let r = UIResponder.rexCurrentFirstResponder(), !(r is GhosttyTerminalView || r is TerminalHost) {
            field = r
            _ = r.resignFirstResponder()
        }
        keyCover?.makeKey()
        // SwiftUI makes its own window the key one at a launch, after the cover is up.
        keyObserver = NotificationCenter.default.addObserver(forName: UIWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.holding, let cover = self.keyCover, !cover.isKeyWindow else { return }
                cover.makeKey()
            }
        }
        // That window also shows only then, and VoiceOver must not read it either.
        showObserver = NotificationCenter.default.addObserver(forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self, self.holding { self.quiet() }
            }
        }
    }

    /// The cover that takes the keys: the one over the window that had them.
    private var keyCover: LockWindow? {
        windows.first { $0.windowScene === held?.uiWindow?.windowScene } ?? windows.first
    }

    private func lift() {
        // A window that is away still keeps its cover.
        let away = scenes.filter { model.lock.isAway($0) }
        guard up else { return UIView.performWithoutAnimation { cover(away) } }
        up = false
        let front = held ?? model.front
        held = nil
        let app = front.uiWindow
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        keyObserver = nil
        if let showObserver { NotificationCenter.default.removeObserver(showObserver) }
        showObserver = nil
        UIView.performWithoutAnimation {
            model.pool.setKeyBarsHidden(false)
            cover(away)
        }
        for w in quieted { w.accessibilityElementsHidden = false }
        quieted = []
        if holding {
            holding = false
            app?.makeKey()
            model.pool.setLocked(false)
            _ = field?.becomeFirstResponder()
            field = nil
            if holdsPad {
                holdsPad = false
                // Once the pane has the keyboard back, which it takes a turn later.
                DispatchQueue.main.async { FitHoldDeferral.set(false, in: app) }
                // A palette opened meanwhile holds the room until it closes.
                if front.goTo == nil { front.palette.padHold.release() }
            }
        }
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }
}

/// The cover's window. `ScreenInspector` never takes it for the app's own.
final class LockWindow: UIWindow {
    /// The highest UIKit allows, which the keyboard's window has too: the one shown last is on top,
    /// and that is the cover.
    static let level = UIWindow.Level(rawValue: 10_000_000)

    let screenView: LockScreenView
    /// It is one of those over the whole app; else only its own window is away.
    fileprivate(set) var overApp = false

    init(scene: UIWindowScene, lock: AppLock) {
        screenView = LockScreenView(lock: lock)
        super.init(windowScene: scene)
        windowLevel = Self.level
        accessibilityViewIsModal = true
        let root = UIViewController()
        root.view = screenView
        rootViewController = root
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The cover is up over the app: what is announced aloud would tell what it hides.
    static var isUp: Bool {
        UIApplication.shared.connectedScenes.contains { ($0 as? UIWindowScene)?.windows.contains { ($0 as? LockWindow)?.overApp == true && !$0.isHidden } == true }
    }
}

extension UIAccessibility {
    /// Announces what happened in the app, unless the lock's cover hides it.
    @MainActor
    static func announce(_ text: String) {
        if !LockWindow.isUp { post(notification: .announcement, argument: text) }
    }
}

/// What the cover shows: the theme's background and the mark; locked, also Unlock.
final class LockScreenView: UIView {
    private let lock: AppLock
    private let mark = UIImageView(image: UIImage(named: LaunchArt.assetName))
    let button = UIButton(type: .system)
    let message = UILabel()

    init(lock: AppLock) {
        self.lock = lock
        super.init(frame: .zero)
        accessibilityViewIsModal = true
        mark.contentMode = .scaleAspectFit
        button.configuration = .filled()
        button.configuration?.title = "Unlock"
        button.configuration?.buttonSize = .large
        button.configuration?.cornerStyle = .capsule
        button.addAction(UIAction { [lock] _ in lock.unlock() }, for: .primaryActionTriggered)
        message.font = .preferredFont(forTextStyle: .subheadline)
        message.adjustsFontForContentSizeCategory = true
        message.numberOfLines = 0
        message.textAlignment = .center
        for v in [mark, message, button] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        let art = LaunchArt.size
        NSLayoutConstraint.activate([
            mark.centerXAnchor.constraint(equalTo: centerXAnchor),
            // A little above the middle; a short window keeps room for the button.
            mark.centerYAnchor.constraint(equalTo: safeAreaLayoutGuide.centerYAnchor, constant: -56),
            mark.widthAnchor.constraint(equalToConstant: art.width * 0.6),
            mark.heightAnchor.constraint(equalToConstant: art.height * 0.6),
            button.topAnchor.constraint(equalTo: mark.bottomAnchor, constant: 28),
            button.centerXAnchor.constraint(equalTo: centerXAnchor),
            message.topAnchor.constraint(equalTo: button.bottomAnchor, constant: 16),
            message.centerXAnchor.constraint(equalTo: centerXAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.widthAnchor, constant: -48),
            message.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The theme's colors, and what the lock's state shows. The mark never moves.
    func refresh(_ theme: TermTheme) {
        overrideUserInterfaceStyle = theme.isDark ? .dark : .light
        backgroundColor = theme.uiBG
        button.configuration?.baseBackgroundColor = theme.uiCursor
        button.configuration?.baseForegroundColor = theme.uiBG
        message.textColor = theme.uiFG
        button.isHidden = lock.state != .locked
        message.isHidden = button.isHidden
        message.text = lock.needsPasscode ? LockCopy.passcodeGone : nil
    }
}

/// The lock's words, here and in Settings.
enum LockCopy {
    static let passcodeGone = "This \(DeviceWord.current) has no passcode. Set one in iOS Settings, then tap Unlock."
    static let passcodeFirst = "Set a passcode in iOS Settings first."
    static let footer = "Asks when you come back after a minute. Notifications, widgets and the watch show that an agent needs you, not what it says."

    static func title(_ method: LockMethod) -> String { "Require \(method.name)" }

    static func refused(_ name: String) -> String {
        "\(name) is off for \(Brand.appName) in iOS Settings, so it asks for the passcode."
    }

    /// The computers whose notifications still carry words: `old` have a Beacon that can't leave
    /// them out, `away` haven't been reached since the setting changed.
    static func stillShown(old: [String], away: [String]) -> [String] {
        func from(_ names: [String]) -> String { "Notifications from \(names.formatted(.list(type: .and))) still show their text" }
        var lines: [String] = []
        if !old.isEmpty { lines.append("\(from(old)). Update \(Brand.beaconName) there.") }
        if !away.isEmpty { lines.append("\(from(away)) until \(Brand.appName) connects there.") }
        return lines
    }
}
