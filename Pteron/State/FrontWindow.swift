import Foundation

/// Which of the app's windows is the one in use: where keys, commands, notices and links go. Pure;
/// `AppWindows` asks it on a touch, a key and a change of scene.
///
/// 1. The one window on screen that the system draws as active. Side by side it draws both so.
/// 2. Else, of those on screen, the one touched, typed in or given a tab last.
/// 3. With none on screen, the one that was in use stays it.
enum FrontWindow {
    struct Window<ID: Equatable> {
        var id: ID
        var onScreen: Bool
        /// The system draws it as active (`UITraitCollection.activeAppearance`).
        var active: Bool
        /// Counts up with each use of any window.
        var lastUse: Int
    }

    static func pick<ID>(_ windows: [Window<ID>], now: ID?) -> ID? {
        let shown = windows.filter(\.onScreen)
        guard !shown.isEmpty else {
            if let now, windows.contains(where: { $0.id == now }) { return now }
            return newest(windows, now: now)
        }
        let active = shown.filter(\.active)
        return active.count == 1 ? active[0].id : newest(shown, now: now)
    }

    /// The one used last; of several never used, the one in use.
    private static func newest<ID>(_ windows: [Window<ID>], now: ID?) -> ID? {
        guard let most = windows.map(\.lastUse).max() else { return nil }
        let last = windows.filter { $0.lastUse == most }
        return (last.first { $0.id == now } ?? last.first)?.id
    }
}
