import Foundation

/// Whether the tab under the launch's splash is live, for the splash, which then opens sooner
/// (docs/architecture.md, The opening). Live is a frame of the active pane, drawn while that pane is current, in
/// the window the launch opens. An early picture and the tab's saved text are not. It is said once, and never
/// once the tab on screen was changed for another, the app's cover was up, or the splash has gone.
@MainActor
final class LaunchLive {
    /// It owns this.
    private unowned let appWindow: WindowModel
    private enum State { case waiting, live, over }
    private var state: State
    private var tell: (@MainActor () -> Void)?
    /// The pane whose frame is waited for.
    private var asked: TerminalHostPool.Key?

    init(appWindow: WindowModel) {
        self.appWindow = appWindow
        state = appWindow.later ? .over : .waiting
    }

    var isWaiting: Bool { state == .waiting }

    /// Calls `body` once, now if it is live already: that may be before the splash begins to move.
    func whenLive(_ body: @escaping @MainActor () -> Void) {
        switch state {
        case .waiting: tell = body
        case .live: body()
        case .over: break
        }
    }

    /// The splash has gone, or what is on screen is no longer what the launch opened.
    func end() {
        state = .over
        tell = nil
    }

    /// A pane has news of its screen, or the saved text over it went.
    func look() {
        guard isWaiting, let (key, host) = live(), asked != key else { return }
        asked = key
        host.term.afterNextFrame { [weak self, weak host] in
            guard let self, self.isWaiting, self.asked == key else { return }
            self.asked = nil
            // All of it again: the frame may be of a pane that isn't the one on screen any more.
            guard let now = self.live(), now.key == key, now.host === host else { return }
            self.came()
        }
    }

    /// A frame of the live pane was drawn. (Internal for tests.)
    func came() {
        guard isWaiting else { return }
        state = .live
        tell?()
        tell = nil
    }

    private func live() -> (key: TerminalHostPool.Key, host: TerminalHost)? {
        guard !appWindow.app.lock.hides else {
            end()
            return nil
        }
        let f = appWindow.savedTabs.facts
        guard appWindow.saved == nil, !f.offline, let tab = f.selection, let active = f.active else { return nil }
        let key = TerminalHostPool.Key(server: tab.serverID, session: tab.sessionID, block: active)
        guard let host = appWindow.app.pool.host(for: key), host.hasLiveScreen else { return nil }
        return (key, host)
    }
}
