import Foundation

/// A tab by its computer and ID. Not by its session, which a tab can leave.
struct TabKey: Hashable {
    var server: UUID
    var window: String
}

extension Selection {
    var tab: TabKey { TabKey(server: serverID, window: windowID) }
}

/// Which window shows a tab that several of the app's windows have selected. A pane has one size on
/// its computer, so one window shows it and the others say where it is (`TabElsewhere`). Pure.
enum TabHolder {
    struct Window<ID: Equatable> {
        var id: ID
        var tab: TabKey?
        var onScreen: Bool
        /// When the person last picked a tab there, or said Show Here. Counts up.
        var took: Int
    }

    /// A window on screen comes before one that isn't, then the one where the tab was picked last,
    /// then the older window.
    static func holder<ID>(of tab: TabKey, in windows: [Window<ID>]) -> ID? {
        var best: Window<ID>?
        for w in windows where w.tab == tab {
            guard let b = best else { best = w; continue }
            if w.onScreen != b.onScreen ? w.onScreen : w.took > b.took { best = w }
        }
        return best?.id
    }
}
