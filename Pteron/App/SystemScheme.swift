import SwiftUI
import UIKit

/// Gives the window the theme's Light or Dark Mode, and reports the system's.
///
/// `preferredColorScheme` on the root would put the theme's mode on the window scene too. The
/// scene then reports that instead of the system's mode, and nothing in the app hears of a change:
/// not one at sunset, not one that arrives a moment after the app came to the front. With the mode
/// on the window only, the scene keeps following the system. Sheets and covers get the window's
/// mode, and may still ask for their own with `preferredColorScheme`.
struct SystemSchemeReader: UIViewRepresentable {
    /// The mode of the theme on screen.
    let isDark: Bool
    let onSystem: (ColorScheme) -> Void

    /// The mode to take from a scene, or nil to keep the one there is. A scene in the background
    /// is no source: the system turns it to Light and Dark Mode in turn for the app switcher's
    /// pictures.
    static func scheme(_ style: UIUserInterfaceStyle, in state: UIScene.ActivationState) -> ColorScheme? {
        guard state == .foregroundActive || state == .foregroundInactive else { return nil }
        switch style {
        case .light: return .light
        case .dark: return .dark
        default: return nil
        }
    }

    func makeUIView(context: Context) -> Reader { Reader() }

    func updateUIView(_ v: Reader, context: Context) {
        v.onSystem = onSystem
        v.style = isDark ? .dark : .light
    }

    final class Reader: UIView {
        var onSystem: (ColorScheme) -> Void = { _ in }
        var style: UIUserInterfaceStyle = .unspecified {
            didSet { applyStyle() }
        }
        private weak var scene: UIWindowScene?
        private var registration: (any UITraitChangeRegistration)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            // A change made in the background is only taken here, on the way to the screen.
            for name in [UIScene.willEnterForegroundNotification, UIScene.didActivateNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(sceneCame(_:)), name: name, object: nil)
            }
        }

        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyStyle()
            watch(window?.windowScene)
        }

        private func applyStyle() {
            guard let window, window.overrideUserInterfaceStyle != style else { return }
            window.overrideUserInterfaceStyle = style
        }

        private func watch(_ new: UIWindowScene?) {
            guard new !== scene else { return }
            if let registration { scene?.unregisterForTraitChanges(registration) }
            scene = new
            registration = new?.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: UIWindowScene, _) in
                self?.report()
            }
            report()
        }

        @objc private func sceneCame(_ n: Notification) {
            guard let from = n.object as? UIWindowScene, from === scene else { return }
            // `willEnterForeground` comes while the scene still counts as in the background.
            report(entering: n.name == UIScene.willEnterForegroundNotification)
        }

        private func report(entering: Bool = false) {
            guard let scene else { return }
            let state = entering ? .foregroundInactive : scene.activationState
            guard let scheme = SystemSchemeReader.scheme(scene.traitCollection.userInterfaceStyle, in: state) else { return }
            // On the way to the screen at once, for the first picture. Else not inside the view
            // update that may have put this view in its window.
            if entering { return onSystem(scheme) }
            DispatchQueue.main.async { [weak self] in self?.onSystem(scheme) }
        }
    }
}
