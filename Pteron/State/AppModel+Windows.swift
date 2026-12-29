import RexKit
import UIKit

/// What the app does as its windows come, go and change places (`AppWindows`).
extension AppModel {
    /// Another window is the one in use now: a launch opens its tab, and its computer comes first.
    func frontChanged() {
        newWindowOfferChanged()
        guard let sel = front.selection else { return }
        if !Self.isTestLaunch, !SampleComputer.isSample(sel.serverID), prefs.lastSelection != sel { prefs.lastSelection = sel }
        if let s = server(sel.serverID), !s.isSample { reconnect.select(s.control) }
    }

    /// ⇧⌘N is the app's where the window in use offers a new one; elsewhere the terminal gets it.
    func newWindowOfferChanged() {
        for s in servers { s.opensWindows = front.offersNewWindow }
    }

    /// `ticket`: what New Window or Move Tab to New Window asked it to show.
    func windowJoined(_ w: WindowModel, ticket: AppWindows.Ticket? = nil) {
        // A window that comes while the app is locked shows nothing either.
        if lock.hides { lockCover.update() }
        forgetOldWindows()
        w.ownTab = w.sceneID.flatMap { prefs.windowTabs[$0] }
        if let tab = ticket?.tab, let s = server(tab.serverID), s.views[tab.sessionID]?.window(tab.windowID) != nil {
            w.select(s, session: tab.sessionID, window: tab.windowID)
            // Only now, with the keys already the new window's.
            ticket?.from?.movedOut(tab)
        } else {
            w.autoSelect()
        }
    }

    func windowClosed(_ w: WindowModel) {
        questions.windowClosed(w)
        w.root.windowClosed()
        w.rootSetup?.close()
        // Its sheet may never hear that it went.
        if let setup = w.sshSetup {
            setup.cancel()
            ssh.ended(setup)
            forgetUnsavedSSH()
        }
        awakeBoards.remove(ObjectIdentifier(w))
        awake.want(.board, !awakeBoards.isEmpty)
    }

    /// The tab a window comes back to after the app ended. Kept only where there can be several: the
    /// one window of an iPhone has `Prefs.lastSelection`.
    func keepTab(of w: WindowModel) {
        guard let id = w.sceneID, let sel = w.selection, prefs.windowTabs[id] != sel else { return }
        prefs.windowTabs[id] = sel
    }

    /// The tabs of windows the person closed for good.
    private func forgetOldWindows() {
        let open = Set(UIApplication.shared.openSessions.map(\.persistentIdentifier))
        let kept = prefs.windowTabs.filter { open.contains($0.key) }
        if kept.count != prefs.windowTabs.count { prefs.windowTabs = kept }
    }

    /// Where a pane asked for from outside opens (`AppWindows.window(for:asked:)`).
    func window(holding block: String?, tab: String?, on s: ServerConnection, asked place: WindowModel? = nil) -> WindowModel {
        guard windowList.several else { return front }
        let held = block.flatMap { b in s.views.values.lazy.compactMap { $0.windowContaining(block: b)?.id }.first } ?? tab
        return windowList.window(for: held.map { TabKey(server: s.id, window: $0) }, asked: place)
    }

    /// The agent board of one window keeps the screen on, or no longer does.
    func board(in w: WindowModel, keepsAwake on: Bool) {
        if on { awakeBoards.insert(ObjectIdentifier(w)) } else { awakeBoards.remove(ObjectIdentifier(w)) }
        awake.want(.board, !awakeBoards.isEmpty)
    }
}
