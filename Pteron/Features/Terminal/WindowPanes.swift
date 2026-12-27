import SwiftUI
import UIKit

/// What belongs to one window about the panes it shows: the agent board and the drawer over them,
/// the vertical bar's Hide Keyboard, the keyboard the palette owes one, and who listens to their
/// keys. The panes themselves are the app's (`TerminalHostPool`), one host each. Owned by the
/// window's root and gone with it: a root the system builds anew starts with nothing over its
/// panes, and a host that comes over from the old one is told so (`take`).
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
        host.setCovered(covered)
        host.setUnderDrawer(false, restore: false)
        host.onKeyPress = onKeyPress
        if host.barHidesKeyboard { hideKeyboard.set(key, shown: true) }
    }

    /// The pane is another window's now, or its host stopped.
    func drop(_ host: TerminalHost, key: TerminalHostPool.Key) {
        hosts.remove(host)
        host.windowPanes = nil
        hideKeyboard.set(key, shown: false)
    }

    /// The agent board covers every pane (`TerminalHost.setCovered`), the ones made later too.
    @ObservationIgnored private(set) var covered = false
    /// A hardware key reached a pane. The hosts are told only while someone listens.
    @ObservationIgnored var onKeyPress: (() -> Void)? {
        didSet { for host in hosts.allObjects { host.onKeyPress = onKeyPress } }
    }

    /// `softwareKeyboard`: the software keyboard is on screen as the cover comes.
    func setCovered(_ c: Bool, softwareKeyboard: Bool = false) {
        guard c != covered else { return }
        covered = c
        for host in hosts.allObjects { host.setCovered(c, softwareKeyboard: softwareKeyboard) }
    }

    /// The sidebar's drawer came over the panes with the software keyboard up, or went
    /// (`TerminalHost.setUnderDrawer`).
    func setUnderDrawer(_ up: Bool, restore: Bool = true) {
        for host in hosts.allObjects { host.setUnderDrawer(up, restore: restore) }
    }

    /// A keyboard the palette owes the pane it showed (`owe`): shown or quiet, until it expires.
    @ObservationIgnored private var owed: (key: TerminalHostPool.Key, quiet: Bool, until: CFTimeInterval)?
    @ObservationIgnored private var owedExpiry: DispatchWorkItem?
    /// Told once when an owed keyboard was taken or ran out.
    @ObservationIgnored var onOwedSettled: (() -> Void)?
    static let owedLifetime: CFTimeInterval = 2

    /// The palette showed another pane while the keyboard was up: that pane's host takes it once
    /// it is active and on screen, also a host that is still to be made (another session or
    /// server). It runs out after `owedLifetime`, so a later pane switch never raises it unasked.
    func owe(_ key: TerminalHostPool.Key, quiet: Bool) {
        owedExpiry?.cancel()
        owed = (key, quiet, CACurrentMediaTime() + Self.owedLifetime)
        let work = DispatchWorkItem { [weak self] in self?.settleOwed() }
        owedExpiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.owedLifetime, execute: work)
    }

    /// Whether `key`'s host, which asked at `asked`, takes a keyboard, and quietly or not; at
    /// most once. In time is by when it asked: a stall before its turn must not cost it. The pane
    /// keeps its ID when its tab moves to another session, so the session doesn't count.
    func takeOwed(_ key: TerminalHostPool.Key, asked: CFTimeInterval = CACurrentMediaTime()) -> Bool? {
        guard let o = owed, o.key.server == key.server, o.key.block == key.block, asked < o.until else { return nil }
        settleOwed()
        return o.quiet
    }

    private func settleOwed() {
        guard owed != nil else { return }
        owed = nil
        owedExpiry?.cancel()
        owedExpiry = nil
        onOwedSettled?()
    }
}
