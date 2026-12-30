import Foundation
import SwiftUI

/// A window's tab as it was last seen, over the live one, which is locked meanwhile: when it comes, what
/// it shows and when it goes (docs/architecture.md, Last tab). The view is `SavedTabView`; that it
/// shows and that the tab under it is locked are one thing, `WindowModel.saved`.
@MainActor
@Observable
final class SavedTabs {
    /// It owns this.
    @ObservationIgnored private unowned let appWindow: WindowModel
    /// The computer is out of reach and there is nothing to read: the offline screen covers the tab.
    private(set) var card = false
    /// The saved panes on screen, for the finger that may be on one.
    @ObservationIgnored let readers = NSHashTable<SavedPaneView>.weakObjects()
    /// The pane whose text is being taken, or had none.
    @ObservationIgnored private var asked: TerminalHostPool.Key?
    @ObservationIgnored private var serial = 0
    /// Reads the text off the main thread. Tests put their own here.
    @ObservationIgnored var read: @Sendable (SavedTabSource) async -> SavedTab? = { source in
        await Task.detached(priority: .userInitiated) { source.read() }.value
    }

    init(appWindow: WindowModel) { self.appWindow = appWindow }

    private var app: AppModel { appWindow.app }

    // MARK: When it goes

    /// What the saved view's stay is decided from, all of it observed.
    struct Facts: Equatable {
        /// The tab the window shows, whether or not it is loaded.
        var selection: Selection?
        /// The live tab's active pane, if it is loaded and draws as a terminal.
        var active: String?
        var loaded = false
        var offline = false
        /// The saved tab's computer has been read and doesn't have it.
        var gone = false
        /// That computer is still added, at the same address, and the text isn't too old.
        var kept = true
    }

    enum Step: Equatable { case stay, go, swap }

    /// `live`: the active pane shows its newest screen, itself or as an early picture. `closed`: that pane.
    /// `reading`: a finger is on the text.
    nonisolated static func step(_ tab: SavedTab, _ f: Facts, live: Bool, closed: Bool, reading: Bool) -> Step {
        // No tab yet: a launch waits for its computer.
        guard f.kept, !f.gone, f.selection == nil || f.selection == tab.selection else { return .go }
        if f.loaded, f.active != tab.active || closed { return .go }
        return f.loaded && !f.offline && live && !reading ? .swap : .stay
    }

    /// The saved tab's facts, else the ones of the tab on screen.
    var facts: Facts {
        var f = Facts(selection: appWindow.selection)
        let current = appWindow.current
        if let current {
            f.loaded = true
            let active = ActivePane.of(current.window, phone: app.focusedPane[current.window.id])
            f.active = active.flatMap { id in
                current.window.block(id).flatMap { current.server.drawsAsTerminal($0) ? id : nil }
            }
        }
        guard let tab = appWindow.saved?.tab else {
            f.offline = current?.server.showsOffline == true
            return f
        }
        guard let server = app.server(tab.selection.serverID), server.config.url == tab.address, !LastTabStore.isOld(tab.date) else {
            f.kept = false
            return f
        }
        f.offline = server.showsOffline
        // Read, and not there; or another window of the app shows it. A session that is in the list and
        // couldn't be read says nothing about its tabs.
        let session = tab.selection.sessionID
        let there = server.views[session].map { $0.window(tab.selection.windowID) != nil } ?? server.sessions.contains { $0.id == session }
        f.gone = server.synced && !there || (appWindow.selection == tab.selection && !appWindow.holdsTab)
        return f
    }

    /// The text that went for an early picture on a pane with no screen of its own. If its computer goes out
    /// of reach before that pane has one, the text is all there is to read, so it is back.
    @ObservationIgnored private var behindPicture: SavedTab?

    /// Something of the facts changed, a pane has news of its screen, or a finger was lifted.
    func look() {
        let f = facts
        if let saved = appWindow.saved {
            switch step(saved.tab, f) {
            case .stay: return
            case .swap: return swap(saved)
            case .go:
                appWindow.saved = nil
                asked = nil
                return look()
            }
        }
        // Another tab was shown: this one may have been live since.
        if behindPicture?.selection != f.selection { behindPicture = nil }
        if f.offline, let tab = behindPicture {
            behindPicture = nil
            if host(tab)?.hasScreen != true {
                settle(card: false)
                appWindow.saved = .init(tab: tab)
                // Asked as for any saved text: its computer, its pane, its age.
                return look()
            }
        }
        guard f.offline, let current = appWindow.current, let active = f.active else { return settle(card: f.offline) }
        let key = TerminalHostPool.Key(server: current.server.id, session: current.view.sessionID, block: active)
        if hasNothingToRead(key) { settle(card: true) } else { take(key) }
    }

    /// The pane closed, so its text is no screen to come back to, or the text is too old to show. One that
    /// has no terminal yet may get it in the layout that is due.
    private func hasNothingToRead(_ key: TerminalHostPool.Key) -> Bool {
        guard let host = app.pool.host(for: key) else { return false }
        return host.paneClosed || host.lastCurrent.map { LastTabStore.isOld($0) } == true
    }

    private func step(_ tab: SavedTab, _ f: Facts) -> Step {
        let host = host(tab)
        return Self.step(tab, f, live: host?.hasLiveScreen == true || host?.showsPicture == true, closed: host?.paneClosed == true,
                         reading: readers.allObjects.contains { $0.inUse })
    }

    private func host(_ tab: SavedTab) -> TerminalHost? {
        app.pool.host(for: .init(server: tab.selection.serverID, session: tab.selection.sessionID, block: tab.active))
    }

    /// The live pane is current: the view goes in the frame after that pane has drawn, if all of it is
    /// still so. An early picture is laid out already, and the terminal under it may have nothing to draw:
    /// the view goes in this turn.
    private func swap(_ saved: WindowModel.SavedView) {
        guard let host = host(saved.tab) else { return }
        let go: @MainActor () -> Void = { [weak self, weak host] in
            guard let self, let host, let now = self.appWindow.saved, now.id == saved.id, self.step(now.tab, self.facts) == .swap else { return }
            self.behindPicture = host.hasScreen ? nil : now.tab
            self.appWindow.saved = nil
            self.settle(card: false)
        }
        if host.showsPicture { go() } else { host.term.afterNextFrame(go) }
    }

    // MARK: At a launch

    /// The tab this launch opens, as it was when the app was left; nil once it is decided whether to show it.
    @ObservationIgnored private var offered: SavedTab?
    @ObservationIgnored private var splashOpen = false

    func offer(_ tab: SavedTab) {
        offered = tab
        showOffered()
    }

    /// The launch's splash starts to open. Not before: a launch that is ready under it makes no second
    /// terminal.
    func splashOpens() {
        splashOpen = true
        showOffered()
    }

    /// Once: the tab is the one the launch opens, no other has been shown, and its pane shows no
    /// screen, nor an early picture.
    private func showOffered() {
        guard splashOpen, let tab = offered else { return }
        offered = nil
        guard !appWindow.later, appWindow.saved == nil, app.launchTab(for: appWindow).last == tab.selection,
              appWindow.selection == nil || appWindow.selection == tab.selection, host(tab).map({ $0.hasScreen || $0.showsPicture }) != true else { return }
        settle(card: false)
        appWindow.saved = .init(tab: tab)
        // Its computer may have been read without it, or be another by now.
        look()
    }

    /// What the app keeps of the window's tab as it goes to the background. A tab whose saved text shows
    /// has nothing newer, nor has one whose pane has no screen of its own or has closed. A screen whose
    /// stream has dropped is kept with the date it was last current: the phone may have just gone offline.
    func leaving() -> LastTabStore.Tab {
        if let saved = appWindow.saved { return .saved(saved.tab) }
        guard let sel = appWindow.selection, !SampleComputer.isSample(sel.serverID), let source = source(),
              let host = host(source.tab), !host.paneClosed, !LastTabStore.isOld(source.tab.date) else { return .keep }
        behindPicture = nil
        return .live(source)
    }

    // MARK: While the computer is out of reach

    private func settle(card on: Bool) {
        serial += 1
        asked = nil
        if card != on { card = on }
    }

    /// Takes the text of the panes on screen, once for each time their computer goes, and shows it.
    private func take(_ key: TerminalHostPool.Key) {
        guard asked != key else { return }
        // The offline screen of a tab before stays up until it is known what this one shows.
        serial += 1
        asked = key
        let mine = serial
        // After the layout this change asked for: the panes of a tab that was just picked have their
        // places by then.
        Task { [weak self, weak window = appWindow] in
            guard let self, window != nil, self.serial == mine else { return }
            guard let source = self.source(), source.tab.active == key.block else { return self.card = true }
            let tab = await self.read(source)
            // The window can have gone during the read, and this doesn't keep it. Another tab, or the
            // computer is back: that has been looked at.
            guard let window, !window.closed, self.serial == mine, window.selection == source.tab.selection else { return }
            // What changed and nobody has said yet.
            let f = self.facts
            guard f.offline, f.active == key.block, !self.hasNothingToRead(key) else { return self.look() }
            guard let tab else { return self.card = true }
            window.saved = .init(tab: tab)
            self.card = false
        }
    }

    /// The tab on screen, to be read; nil when its active pane has no screen.
    func source() -> SavedTabSource? {
        guard let current = appWindow.current, let sel = appWindow.selection, let active = facts.active,
              let front = host(active, in: sel), front.hasScreen else { return nil }
        let name = app.fonts.face?.choice.regular ?? ""
        var tab = SavedTab(selection: sel, address: current.server.config.url, active: active,
                           title: WindowTitle.of(current.window, server: current.server), canvas: .zero, reach: 0,
                           look: .init(font: name, size: app.prefs.fontSize), date: front.lastCurrent ?? Date(), panes: [])
        var cores: [GhosttyCore] = []
        if let area = appWindow.paneArea,
           let places = area.places(of: current.window, active: active, zoomed: PhoneState.shared.zoomed.contains(sel.windowID),
                                    fontSize: app.prefs.fontSize),
           places.contains(where: { $0.block == active }) {
            let hosts = places.compactMap { p in host(p.block, in: sel).map { (p, $0) } }.filter { $0.1.hasScreen }
            if hosts.count == places.count {
                (tab.canvas, tab.reach) = (area.canvas, area.reach)
                tab.panes = hosts.map { .init(block: $0.0.block, rect: $0.0.rect, text: "", cols: 0, rows: 0) }
                cores = hosts.map { $0.1.term.core }
            }
        }
        if cores.isEmpty {
            tab.panes = [.init(block: active, rect: nil, text: "", cols: 0, rows: 0)]
            cores = [front.term.core]
        }
        return SavedTabSource(tab: tab, cores: cores)
    }

    private func host(_ block: String, in sel: Selection) -> TerminalHost? {
        app.pool.host(for: .init(server: sel.serverID, session: sel.sessionID, block: block))
    }
}

extension RexCommand {
    /// Of a tab's commands, those that run while its saved text shows: they lead to another place and
    /// touch nothing in a tab nobody sees.
    var runsOverSavedTab: Bool {
        switch self {
        case .nextTab, .previousTab, .goToTab, .tabOverview, .goTo: true
        case .renameSession, .closeSession, .closeOtherTabs, .moveTabToNewWindow: false
        default: !isWindowCommand
        }
    }
}
