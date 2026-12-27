import UIKit

/// Reads what covers the app's screen from UIKit. Which panes are on screen is `VisiblePanes`.
@MainActor
enum ScreenInspector {
    /// The app's own key window, for the test launches that have no `WindowModel` at hand; everything
    /// else asks its own (`WindowModel.uiWindow`). While the lock's cover has the keys, the window
    /// under it.
    static var keyWindow: UIWindow? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        let key = windows.first(where: \.isKeyWindow)
        guard key is LockWindow else { return key }
        return windows.first { !($0 is LockWindow) && $0.windowLevel == .normal && !$0.isHidden }
    }

    /// A sheet, full-screen cover or alert is over the window's main screen.
    static func modalPresented(over window: UIWindow?) -> Bool {
        guard let presented = window?.rootViewController?.presentedViewController else { return false }
        return !presented.isBeingDismissed
    }

    /// Closes whatever is presented over the main screen, so a pane opened from a push shows.
    static func dismissModals(over window: UIWindow?) {
        guard modalPresented(over: window) else { return }
        window?.rootViewController?.dismiss(animated: true)
    }
}
