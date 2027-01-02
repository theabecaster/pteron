import Foundation

/// Whether the tab under the launch's splash is live, for the splash, which then opens sooner
/// (docs/architecture.md, The opening). Live is the active pane on the display, in this window and with nothing
/// of the app's over it, while that pane is current. An early picture and the tab's saved text are not. It is
/// said once, and never where the splash is to take its time: another tab or pane was shown or asked for
/// (`AppModel.leavesLaunchTab`), or the app's lock was on.
@MainActor
final class LaunchLive {
    /// It owns this.
    private unowned let appWindow: WindowModel
    /// Nobody has been told, and somebody may still be.
    private(set) var isWaiting: Bool
    private var tell: (@MainActor () -> Void)?
    /// The pane the launch opened, from when its tab was chosen and loaded.
    private var pane: TerminalHostPool.Key?
    /// Tests put their own here.
    lazy var isLive: @MainActor () -> Bool = { [unowned self] in self.paneIsLive() }

    init(appWindow: WindowModel) {
        self.appWindow = appWindow
        isWaiting = !appWindow.later && !appWindow.app.lock.hides
    }

    /// Calls `body` once, now if it is live already: that may be before the splash begins to move.
    func whenLive(_ body: @escaping @MainActor () -> Void) {
        guard isWaiting else { return }
        tell = body
        look()
    }

    /// The splash takes its time, or has gone.
    func end() {
        isWaiting = false
        tell = nil
    }

    /// A pane has news of its screen, the saved text over it went, or another pane may be the active one.
    func look() {
        guard isWaiting, isLive(), let tell else { return }
        end()
        tell()
    }

    /// The window's tabs or panes changed, if only for a moment: the launch's pane has come, or may have gone.
    func panesChanged() {
        if isWaiting { _ = launchPane(appWindow.savedTabs.facts) }
    }

    /// The pane the launch opened. Once another one is the active one, or none, the splash takes its time.
    private func launchPane(_ f: SavedTabs.Facts) -> TerminalHostPool.Key? {
        let key = f.selection.flatMap { tab in
            f.active.map { TerminalHostPool.Key(server: tab.serverID, session: tab.sessionID, block: $0) }
        }
        if pane == nil { pane = key }
        if pane != key { end() }
        return pane == key ? key : nil
    }

    private func paneIsLive() -> Bool {
        let f = appWindow.savedTabs.facts
        guard let key = launchPane(f), appWindow.saved == nil, !f.offline, !appWindow.isCovered, let host = appWindow.app.pool.host(for: key),
              host.windowPanes === appWindow.panes, let window = host.window, window === appWindow.uiWindow,
              host.hasLiveScreen, host.early.view == nil, host.early.leaving == nil else { return false }
        switch host.liveFrame {
        case .shown where host.isCurrent(): return true
        // It fell behind since, nobody waited as it came, or the display never said that it showed it.
        case .shown, .drawn, .none: host.askForLiveFrame(onceCurrent: true)
        case .due: break
        }
        return false
    }
}
