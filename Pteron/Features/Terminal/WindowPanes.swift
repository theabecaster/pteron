import SwiftUI
import UIKit

/// What belongs to one window about the panes it shows: the agent board and the drawer over them,
/// the vertical bar's Hide Keyboard, and who listens to their keys. The panes themselves are the
/// app's (`TerminalHostPool`), one host each. Owned by the window's root and gone with it: a root
/// the system builds anew starts with nothing over its panes, and a host that comes over from the
/// old one is told so (`take`).
@MainActor
@Observable
final class WindowPanes {
    /// The hosts this window showed last. A parked one stays in until another window takes it.
    @ObservationIgnored private let hosts = NSHashTable<TerminalHost>.weakObjects()

    /// The vertical bar's Hide Keyboard item: the pane whose key bar it hides now. Only the tab's
    /// toolbar reads it, where the system has a vertical bar.
    let hideKeyboard = HideKeyboardItem()

    /// A container of this window shows `host` now (`PaneHostView.Container.adopt`). What lay over
    /// the pane in the window it came from doesn't here.
    func take(_ host: TerminalHost, key: TerminalHostPool.Key) {
        guard host.windowPanes !== self else { return }
        host.windowPanes?.drop(host, key: key)
        host.windowPanes = self
        hosts.add(host)
        host.setWindowAway(away)
        host.setOtherWindowInUse(otherInUse)
        host.setCovered(covered)
        host.setUnderSaved(underSaved)
        host.setUnderSplash(appWindow?.underSplash == true)
        host.setUnderDrawer(false, restore: false)
        if host.barHidesKeyboard { hideKeyboard.set(key, shown: true) }
    }

    /// The pane is another window's now, or its host stopped.
    func drop(_ host: TerminalHost, key: TerminalHostPool.Key) {
        hosts.remove(host)
        // An input method's text that is open under the splash goes here, and this window is the one to say so.
        if host.underSplash, host.term.isComposing { appWindow?.lostKeys() }
        host.windowPanes = nil
        host.setUnderSaved(false)
        host.setUnderSplash(false)
        hideKeyboard.set(key, shown: false)
        appWindow?.launchLive.panesChanged()
    }

    /// The window whose panes these are.
    @ObservationIgnored weak var appWindow: WindowModel?
    /// The root is in no window now, after it was in one: its window is gone, or a full-screen cover
    /// lies over it. Written by the root.
    @ObservationIgnored var outOfWindow = false
    /// The app's window closed for good (`AppWindows.sceneGone`).
    @ObservationIgnored var closed = false
    /// Another root shows this window now, or the window is gone: what this one still asks of its panes
    /// counts no more.
    var retired: Bool { closed || appWindow?.panes.map { $0 !== self } == true }

    /// Whether a container of this root may show a pane's one terminal (`TerminalHostPool.target`). The
    /// system can keep an old root for a while, and it still follows the tab: it, and a root in the
    /// background, must not take a pane from the window that shows it. A container that is in a window
    /// itself proves its root is there.
    func mayTake(inWindow: Bool) -> Bool { !retired && !away && (inWindow || !outOfWindow) }

    /// The window left the screen while another of the app's stayed: its panes draw and claim nothing.
    @ObservationIgnored private(set) var away = false
    /// Another of the app's windows is the one in use (`AppWindows.front`).
    @ObservationIgnored private(set) var otherInUse = false

    func setAway(_ on: Bool) {
        guard on != away else { return }
        away = on
        for host in hosts.allObjects { host.setWindowAway(on) }
        // Panes its tab got meanwhile.
        if !on { appWindow?.app.pool.show(panesOf: self) }
    }

    func setOtherInUse(_ on: Bool) {
        guard on != otherInUse else { return }
        otherInUse = on
        for host in hosts.allObjects { host.setOtherWindowInUse(on) }
    }

    /// The agent board covers every pane (`TerminalHost.setCovered`), the ones made later too.
    @ObservationIgnored private(set) var covered = false
    /// A hardware key reached a pane. The hosts ask for it at each one (`TerminalHost.onKeyPress`).
    @ObservationIgnored var onKeyPress: (() -> Void)?

    /// `softwareKeyboard`: the software keyboard is on screen as the cover comes.
    func setCovered(_ c: Bool, softwareKeyboard: Bool = false) {
        guard c != covered else { return }
        covered = c
        for host in hosts.allObjects { host.setCovered(c, softwareKeyboard: softwareKeyboard) }
    }

    /// The tab's saved text lies over them (`WindowModel.saved`), also over the ones made later.
    @ObservationIgnored private var underSaved = false

    func setUnderSaved(_ on: Bool) {
        guard on != underSaved else { return }
        underSaved = on
        // Asked before the first of them gives the keyboard up.
        let all = hosts.allObjects, keyboard = on && all.contains(where: \.hasKeyboard)
        for host in all { host.setUnderSaved(on, keyboard: keyboard) }
    }

    /// The launch's splash hides them (`WindowModel.underSplash`), also the ones made later.
    func setUnderSplash(_ on: Bool) {
        for host in hosts.allObjects { host.setUnderSplash(on) }
    }

    /// Something waits to see a live pane: the saved text to go, or a launch's splash to open sooner.
    var awaitsLiveFrame: Bool { underSaved || appWindow?.launchLive.isWaiting == true }

    /// A pane has news of its screen: it is current or on the display, shows an early picture or no longer, or closed.
    /// `forSplash`: false where that is only one more frame that the display didn't say it showed.
    func screenNews(forSplash: Bool = true) {
        guard awaitsLiveFrame else { return }
        // Not in the stream's own turn.
        Task { [weak self] in
            guard let self, let appWindow = self.appWindow else { return }
            if self.underSaved { appWindow.savedTabs.look() }
            if forSplash { appWindow.launchLive.look() }
        }
    }

    /// The sidebar's drawer came over the panes with the software keyboard up, or went
    /// (`TerminalHost.setUnderDrawer`).
    func setUnderDrawer(_ up: Bool, restore: Bool = true) {
        for host in hosts.allObjects { host.setUnderDrawer(up, restore: restore) }
    }

    /// The keyboard owed to one of them. The window's own once this is the panes of its root
    /// (`WindowModel.panes`).
    @ObservationIgnored var owedKeyboard = OwedKeyboard()
    /// Told once when an owed keyboard was taken or ran out.
    var onOwedSettled: (() -> Void)? {
        get { owedKeyboard.onSettled }
        set { owedKeyboard.onSettled = newValue }
    }
    static let owedLifetime: CFTimeInterval = 2

    func owe(_ key: TerminalHostPool.Key, quiet: Bool) { owedKeyboard.owe(key, quiet: quiet) }

    func takeOwed(_ key: TerminalHostPool.Key, asked: CFTimeInterval = CACurrentMediaTime()) -> Bool? {
        owedKeyboard.take(key, asked: asked)
    }
}

/// A keyboard the palette owes the pane it showed: shown or quiet, until it is taken or runs out.
/// `WindowModel` keeps it, not the root: when the system builds the root anew in between, the pane
/// still gets it in the new one, and with no new root it runs out all the same, which ends the
/// palette's hold on the keyboard's room (`PadHold`).
@MainActor
final class OwedKeyboard {
    private var owed: (key: TerminalHostPool.Key, quiet: Bool, until: CFTimeInterval)?
    private var expiry: DispatchWorkItem?
    /// Told once when it was taken or ran out.
    var onSettled: (() -> Void)?
    /// Tests put their own here.
    var lifetime = WindowPanes.owedLifetime

    /// The palette showed another pane while the keyboard was up: that pane's host takes it once
    /// it is active and on screen, also a host that is still to be made (another session or
    /// server). It runs out after `lifetime`, so a later pane switch never raises it unasked.
    func owe(_ key: TerminalHostPool.Key, quiet: Bool) {
        expiry?.cancel()
        owed = (key, quiet, CACurrentMediaTime() + lifetime)
        let work = DispatchWorkItem { [weak self] in self?.settle() }
        expiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime, execute: work)
    }

    /// Whether `key`'s host, which asked at `asked`, takes a keyboard, and quietly or not; at
    /// most once. In time is by when it asked: a stall before its turn must not cost it. The pane
    /// keeps its ID when its tab moves to another session, so the session doesn't count.
    func take(_ key: TerminalHostPool.Key, asked: CFTimeInterval) -> Bool? {
        guard let o = owed, o.key.server == key.server, o.key.block == key.block, asked < o.until else { return nil }
        settle()
        return o.quiet
    }

    private func settle() {
        guard owed != nil else { return }
        owed = nil
        expiry?.cancel()
        expiry = nil
        onSettled?()
    }
}
