import RexKit
import SwiftUI

/// What one window of the app shows: its tab, its palette, its sheets, and the way back. What the
/// app knows, whatever shows it, is `AppModel`'s, which owns the windows and hands each one to its
/// root (docs/architecture.md, Windows).
///
/// The window is the app's own. Rex's window is a tab (`WindowInfo`).
@MainActor
@Observable
final class WindowModel {
    /// It owns this one, and outlives it.
    @ObservationIgnored unowned let app: AppModel

    /// `later`: not the app's first window (`AppWindows.take`).
    init(app: AppModel, later: Bool = false) {
        self.app = app
        self.later = later
        owedKeyboard.onSettled = { [weak self] in self?.palette.padHold.release() }
        // Now: it goes by whether the app starts locked.
        launchLive = LaunchLive(appWindow: self)
    }

    /// The window its root is in. Written by the root (`WindowReader`).
    @ObservationIgnored weak var uiWindow: UIWindow?
    /// What is this window's about its panes. Its root's; nil while there is none.
    @ObservationIgnored weak var panes: WindowPanes? {
        didSet {
            guard let panes else { return }
            panes.owedKeyboard = owedKeyboard
            panes.appWindow = self
            panes.setAway(!onScreen)
            panes.setOtherInUse(joined && app.front !== self)
            panes.setUnderSaved(saved != nil)
            panes.setUnderSplash(underSplash)
        }
    }
    /// The keyboard its palette owes a pane, which outlives the root that showed the palette.
    @ObservationIgnored let owedKeyboard = OwedKeyboard()

    // MARK: Among the app's windows

    /// Made after the app's first window: it launches nothing, and picks its tab by rules of its own
    /// (`LaunchTab.leftover`).
    @ObservationIgnored let later: Bool
    /// One of the app's windows (`AppWindows`). Until then its root draws nothing.
    var joined = false
    /// The system let go of it while the app has others. For good: a scene that comes later has a window
    /// of its own.
    @ObservationIgnored var closed = false
    /// A root shows it.
    @ObservationIgnored var rooted = false
    /// The system's name for its scene, where the device can show several.
    @ObservationIgnored var sceneID: String?
    /// Its scene is on the screen. With one window it always counts as that.
    var onScreen = true
    @ObservationIgnored var activeAppearance = false
    @ObservationIgnored var lastUse = 0
    /// When the person last picked its tab here (`TabHolder`).
    var took = 0
    /// The sidebar's drawer lies over its tab. Written by the root.
    var drawerUp = false

    var tab: TabKey? { selection?.tab }
    /// It shows its tab; false while another window of the app does.
    var holdsTab: Bool { app.windowList.holds(self) }

    /// Whether what began here may act now on a pane (`block`) or a tab: a pick in the palette, a question
    /// that was answered, a split that comes back, the keyboard handed back. The one rule for them all,
    /// asked at the moment they act. Another window may have the tab by then, with somebody typing in
    /// it, or this one is gone. With one window it is always yes. What the person sent to a pane itself
    /// (a message, files) doesn't ask: it is the pane's, wherever that shows.
    func mayAct(onBlock block: String) -> Bool {
        mayAct { $0.allBlocks.contains { $0.id == block } }
    }

    func mayAct(onTab id: String) -> Bool { mayAct { $0.id == id } }

    private func mayAct(_ shows: (WindowInfo) -> Bool) -> Bool {
        guard !closed else { return false }
        guard app.windowList.several else { return true }
        return current.map { shows($0.window) } == true
    }

    /// Nobody picked another tab here since something began that shows a tab of its own.
    func stays(on shown: Selection?) -> Bool { !closed && selection == shown }

    /// The person touched it or typed in it.
    func used() {
        app.windowList.used(self)
        app.ahead?.touched()
    }

    /// A new window can open beside this one (`NewWindow`). Written by the root; false on an iPhone
    /// that shows one window.
    var offersNewWindow = false {
        didSet { if offersNewWindow != oldValue, app.front === self { app.newWindowOfferChanged() } }
    }

    /// Opens another window beside this one: with `tab`, which moves there, or with one no window shows.
    func openNewWindow(moving tab: Selection? = nil) {
        guard offersNewWindow else { return Haptic.bump() }
        Haptic.tap()
        app.windowList.open(moving: tab, from: self)
    }

    @ObservationIgnored private var useWatch: TouchWatch?

    /// Sees touches and keys in it, only while there is another window.
    func watchUse() {
        guard let uiWindow, useWatch?.view !== uiWindow else { return }
        stopWatchingUse()
        let watch = TouchWatch()
        watch.onTouch = { [weak self] in self?.used() }
        uiWindow.addGestureRecognizer(watch)
        useWatch = watch
    }

    func stopWatchingUse() {
        if let useWatch { useWatch.view?.removeGestureRecognizer(useWatch) }
        useWatch = nil
    }

    /// The window is held weakly: it holds its root, and that this model.
    private struct AppearanceWatch {
        weak var window: UIWindow?
        let token: any UITraitChangeRegistration
    }
    @ObservationIgnored private var appearanceWatch: AppearanceWatch?

    /// Tells when the system draws it as the active window, or no longer.
    func watchAppearance(_ changed: @escaping @MainActor (Bool) -> Void) {
        guard let uiWindow, appearanceWatch?.window !== uiWindow else { return }
        stopWatchingAppearance()
        let token = uiWindow.registerForTraitChanges([UITraitActiveAppearance.self]) { (w: UIWindow, _) in
            changed(w.traitCollection.activeAppearance == .active)
        }
        appearanceWatch = AppearanceWatch(window: uiWindow, token: token)
    }

    func stopWatchingAppearance() {
        if let old = appearanceWatch { old.window?.unregisterForTraitChanges(old.token) }
        appearanceWatch = nil
    }

    /// It covers its screen, so nothing beside it is seen.
    var fillsScreen: Bool {
        guard let uiWindow, let screen = uiWindow.windowScene?.screen else { return false }
        return uiWindow.bounds.size == screen.bounds.size
    }

    /// A keyboard on another screen, where another window of the app is, is that window's.
    func ignoresKeyboard(on screen: UIScreen?) -> Bool {
        guard app.windowList.several, let screen, let own = uiWindow?.windowScene?.screen, own !== screen else { return false }
        return app.windows.contains { $0 !== self && $0.uiWindow?.windowScene?.screen === screen }
    }

    // MARK: Commands

    /// Latest requested command; observe it with `CommandListener`.
    var lastCommand: CommandRequest?
    func perform(_ command: RexCommand) { lastCommand = CommandRequest(command: command) }

    @ObservationIgnored private var handled: UUID?

    /// True for the first handler that sees this request, so a command never runs twice
    /// (RootView and a WindowScreen both listen, and screens can overlap during a transition).
    func claim(_ r: CommandRequest) -> Bool {
        guard handled != r.id else { return false }
        handled = r.id
        return true
    }

    /// `claim`, and whether the command runs: over a tab's saved text only one that leads elsewhere does.
    func takes(_ r: CommandRequest) -> Bool {
        guard claim(r) else { return false }
        guard saved == nil || r.command.runsOverSavedTab else {
            Haptic.bump()
            return false
        }
        return true
    }

    /// Opens, runs and closes the palette, and keeps what outlives it: the runs a server's
    /// question may belong to, the questions waiting their turn, the keyboard hold.
    @ObservationIgnored private(set) lazy var palette = GoToCenter(appWindow: self)
    /// An agent's last answer, in a sheet (docs/last-answer.md).
    @ObservationIgnored private(set) lazy var answers = LastAnswers(appWindow: self)
    /// What an agent asks, in a sheet (docs/agent-choices.md).
    @ObservationIgnored private(set) lazy var choices = AgentChoices(appWindow: self)
    /// A command that waits for root, in a sheet (docs/root-commands.md).
    @ObservationIgnored private(set) lazy var root = RootApprovals(appWindow: self)

    // MARK: The tab as it was last seen

    struct SavedView {
        let id = UUID()
        let tab: SavedTab
    }

    /// Set, the tab's saved text shows and the live tab under it takes nothing; nil, neither. The one
    /// place for both, so the tab is never locked with nothing over it (`SavedTabs`).
    var saved: SavedView? {
        didSet {
            guard (saved == nil) != (oldValue == nil) else { return }
            LinkMarks.mark("saved", saved == nil ? "off" : "on")  // PERF
            panes?.setUnderSaved(saved != nil)
            if saved != nil { goTo?.dropTarget() } else { launchLive.look() }
        }
    }
    @ObservationIgnored private(set) lazy var savedTabs = SavedTabs(appWindow: self)
    /// For the launch's splash over it.
    @ObservationIgnored private(set) var launchLive: LaunchLive!
    /// The launch's splash hides the window, until it begins to open: nothing typed or tapped is meant for what
    /// is under it (`LaunchTransition`).
    @ObservationIgnored var underSplash = false {
        didSet {
            guard underSplash != oldValue else { return }
            panes?.setUnderSplash(underSplash)
            guard !underSplash, losesKeys else { return }
            losesKeys = false
            if !closed { Notice.shared.show(Messages.stillReconnecting, style: .neutral, in: self) }
        }
    }
    /// Something was typed under the splash, in whichever pane: said once, as it opens.
    @ObservationIgnored private var losesKeys = false
    func lostKeys() { losesKeys = true }
    /// The area the panes of the tab on screen have. Written by `WindowScreen`, read as they are saved.
    @ObservationIgnored var paneArea: PaneArea?

    // MARK: The tab on screen

    /// The tab on screen. The app remembers it (`AppModel.showed`).
    var selection: Selection? {
        didSet {
            if oldValue != nil, selection != oldValue { launchLive.end() }
            guard let selection, selection != oldValue else { return }
            launchLive.panesChanged()
            // Whatever tab shows now, it is no longer on its way from Navigate Back.
            arriving = nil
            noteVisit()
            app.showed(selection, in: self)
        }
    }
    /// The panes that tab shows. Written by `WindowScreen`, read by `AwakeWatcher` and `ResultLooker`.
    var shownPanes: ScreenAwake.Panes?
    /// Latest request to show a tab; RootView observes it and takes it (`takeOpenRequest`).
    var openRequest: OpenRequest?
    /// The last request a root took, or that the person's own later pick took the place of.
    @ObservationIgnored private var requestDone: UUID?

    /// A root has still to show the tab that this asked for, and puts away every sheet as it does.
    func waits(_ r: OpenRequest) -> Bool { openRequest?.id == r.id && r.id != requestDone }

    /// The tab that this asked for came on screen and is still there, in this window, and none was asked for since.
    func shows(_ r: OpenRequest) -> Bool { openRequest?.id == r.id && r.id == requestDone && selection == r.selection && holdsTab }

    /// The request that is still to be shown, once. A root the system builds anew finds one here
    /// that came while there was none, and never one that was shown before.
    func takeOpenRequest() -> OpenRequest? {
        guard let r = openRequest, r.id != requestDone else { return nil }
        requestDone = r.id
        return r
    }

    /// The tab it shows; nil also while another window of the app shows the selected one.
    var current: (server: ServerConnection, view: SessionView, window: WindowInfo)? {
        holdsTab ? selected : nil
    }

    /// The selected tab, whichever window shows it.
    var selected: (server: ServerConnection, view: SessionView, window: WindowInfo)? {
        guard let sel = selection, let s = app.server(sel.serverID), let v = s.views[sel.sessionID],
              let w = v.window(sel.windowID) else { return nil }
        return (s, v, w)
    }

    /// `byUser`: the user chose this tab. False when the app moves by itself (the tab on screen
    /// closed and the next one shows): that is no tap, and asks no connection for an attempt.
    func select(_ server: ServerConnection, session: String, window: String, block: String? = nil,
                byUser: Bool = true) {
        guard !closed else { return }
        let tap = AppModel.isTap(from: selection?.serverID, to: server.id, byUser: byUser)
        if byUser {
            app.awake.chose()
            requestDone = openRequest?.id
            left = nil
            app.windowList.took(self)
            used()
        }
        selection = Selection(serverID: server.id, sessionID: session, windowID: window)
        if let block { app.focusedPane[window] = block }
        // The sample is no computer the reconnect budget knows.
        if app.front === self { app.reconnect.select(server.isSample ? nil : server.control) }
        // A computer the user opens does not wait its turn.
        app.startNow(server.id)
        if tap { server.opened() }
        app.lock.whenOpen(.tab) { Task { await server.focusWindow(session, window) } }
    }

    /// Puts a pane on screen: the tab that holds it now, with the pane shown when only one fits. `wid`
    /// is for a pane that isn't given or known. `compose`: with its draft open. False while the session or tab isn't loaded.
    @discardableResult
    func openPane(_ s: ServerConnection, session sid: String, window wid: String?, block bid: String?, compose: Bool = false) -> Bool {
        guard !closed else { return false }
        launchLive.end()
        app.startNow(s.id)
        // A place named before its tab moved to another session, or its pane to another tab (a
        // notification, a widget, a recent): the tab and its panes keep their IDs, so the session and
        // the tab that hold the pane now, else those that hold the tab.
        var sid = sid
        let here = s.views[sid]
        if bid.flatMap({ here?.windowContaining(block: $0) }) == nil,
           let moved = bid.flatMap({ s.session(holding: $0) }) ?? (wid.flatMap { here?.window($0) } == nil ? wid.flatMap { s.session(holdingWindow: $0) } : nil) {
            sid = moved
        }
        guard let v = s.views[sid] else { return false }
        let w = bid.flatMap { v.windowContaining(block: $0) } ?? v.window(wid) ?? (wid == nil && bid == nil ? v.activeWindow : nil)
        guard let w else { return false }
        let pane = w.allBlocks.contains { $0.id == bid } ? bid : nil
        if let pane { app.focusedPane[w.id] = pane }
        openRequest = OpenRequest(selection: Selection(serverID: s.id, sessionID: sid, windowID: w.id))
        if let pane {
            // Both in one: the newest that waits takes the place of all of an older one.
            app.lock.whenOpen(.pane) { [weak app] in
                Task { await s.focus(sid, block: pane) }
                if compose { app?.compose.open(.init(server: s.id, session: sid, block: pane)) }
            }
        }
        return true
    }

    /// A server's views changed. When that took away the tab on screen (its last pane closed, it
    /// was closed, its session ended), shows the next one `CloseNext` picks, in this same turn,
    /// so the empty state never draws in between. Changes elsewhere move nothing.
    func viewsChanged(on server: ServerConnection, old: [String: SessionView]) {
        guard let sel = selection, sel.serverID == server.id else { return }
        launchLive.panesChanged()
        // The tab a launch picked has loaded: where Navigate Back comes back to.
        if navHistory.current == nil { noteVisit() }
        let now = server.views[sel.sessionID]
        guard now?.window(sel.windowID) == nil, let gone = old[sel.sessionID]?.window(sel.windowID) else { return }
        // A sync that couldn't read a session that is still listed: its view comes back.
        if now == nil, server.sessions.contains(where: { $0.id == sel.sessionID }) { return }
        let moved = gone.allBlocks.lazy.compactMap { now?.windowContaining(block: $0.id)?.id }.first
        moveOff(sel, on: server, order: old[sel.sessionID]?.windows.map(\.id) ?? [], movedTo: moved)
    }

    /// The phone's own Close Tab on the tab on screen: once the server has closed it, the next tab
    /// shows without waiting for the session's view to be read again.
    func closedTab(_ sel: Selection) {
        guard selection == sel, let server = app.server(sel.serverID),
              let order = server.views[sel.sessionID]?.windows.map(\.id), order.contains(sel.windowID) else { return }
        moveOff(sel, on: server, order: order, movedTo: nil)
    }

    /// Move Tab to New Window took the tab: this window goes on as if it had closed, and is empty when
    /// there is no other.
    func movedOut(_ sel: Selection) {
        guard selection == sel else { return }
        closedTab(sel)
        if selection == sel { selection = nil }
    }

    private func moveOff(_ sel: Selection, on server: ServerConnection, order: [String], movedTo: String?) {
        let rule = CloseNext(
            closed: sel, order: order, movedTo: movedTo,
            machines: app.servers.map { s in
                CloseNext.Machine(id: s.id, online: s === server || s.phase == .online, sessions: s.sessions.compactMap { e in
                    s.views[e.id].map { v in
                        let tabs = v.windows.map(\.id)
                        return CloseNext.Session(id: e.id, windows: s === server && e.id == sel.sessionID ? tabs.filter { $0 != sel.windowID } : tabs,
                                                 active: v.activeWindowID)
                    }
                })
            },
            recent: app.recentTabs, anySession: !AppModel.isTestLaunch, elsewhere: app.windowList.elsewhere(from: self))
        guard let next = rule.next(), let s = app.server(next.serverID) else { return }
        // The app moves on by itself: not a tap.
        select(s, session: next.sessionID, window: next.windowID, byUser: false)
    }

    /// The computer Undo Close asks: the one on screen, else the first online one that can.
    var undoCloseServer: ServerConnection? {
        if let s = current?.server ?? app.server(selection?.serverID) { return s.canUndoClose ? s : nil }
        return app.servers.first { $0.canUndoClose }
    }

    // MARK: At a launch

    /// The tab `autoSelect()` last put on screen, and how many times it has put one there. A
    /// wait that gives up when the person opens something tells the two apart by them: only a
    /// landing made after the link arrived excuses a changed tab. An older one doesn't, or a tap
    /// on that same tab during the wait would pass for the launch's own move.
    @ObservationIgnored private(set) var autoSelected: Selection? {
        didSet { autoSelects += 1 }
    }
    @ObservationIgnored private(set) var autoSelects = 0

    /// The tab this window had when the system put it away or the app ended (`AppModel.windowTab`).
    @ObservationIgnored var ownTab: Selection?
    /// The scene the app's last window was in, and its tab then, while it has none.
    @ObservationIgnored private var left: (scene: String?, tab: Selection?)?

    /// The app's last window lost its scene. It stays, for the next root.
    func leftScene() {
        left = (sceneID, selection)
        sceneID = nil
    }

    /// Its root is in the scene `id`. Where that is another one than it left, it shows that scene's own
    /// last tab, if it has one, unless something was opened meanwhile.
    func came(to id: String) {
        sceneID = id
        guard let was = left else { return }
        left = nil
        guard was.scene != id, was.scene != nil, selection == was.tab, let own = app.prefs.windowTabs[id], own != selection else { return }
        ownTab = own
        selection = nil
        autoSelect()
    }

    /// Picks something to show on launch.
    func autoSelect() {
        if later { return selectLeftover() }
        // The launch's computer has been read, and nothing of it shows, whatever the others still do.
        defer { if selection == nil, app.servers.contains(where: { $0.synced && $0.control.opensTab }) { app.launchLeads(to: nil) } }
        #if DEBUG
        // `-secondWindow` alone: this window opens nothing real either.
        if SecondWindow.argument != nil, LaunchTab.autoOpen == nil { return }
        #endif
        if let t = app.autoOpenTarget() {
            autoSelected = t
            if selection != t { selection = t }
            return
        }
        #if DEBUG
        // `-sample` restores no saved tab: only its own shows.
        if AppModel.debugSample != nil { return }
        #endif
        // A test launch opens only the session `-autoOpen` names, never a real one by itself.
        guard LaunchTab.picksOnItsOwn(autoOpen: LaunchTab.autoOpen,
                                      arguments: UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain))
        else { return }
        guard selection == nil else { return }
        // The tab viewed last, else the top tab nearest it (`LaunchTab`).
        guard case .show(let sel) = app.launchTab(for: self).pick() else { return }
        autoSelected = sel
        selection = sel
    }

    /// The same for a later window: its own last tab, else the one viewed last that no other window
    /// shows, else none. In a test launch none: it would be a real tab.
    private func selectLeftover() {
        #if DEBUG
        if selection == nil, let sel = SecondWindow.tab(in: app) {
            autoSelected = sel
            selection = sel
        }
        #endif
        guard selection == nil, !AppModel.isTestLaunch,
              LaunchTab.picksOnItsOwn(autoOpen: LaunchTab.autoOpen,
                                      arguments: UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)),
              case .show(let sel) = app.launchTab(for: self).leftover(recent: app.recentTabs) else { return }
        autoSelected = sel
        selection = sel
    }

    /// What the root watches to run `autoSelect()` again: each server's tabs and, until a tab is
    /// on screen, whether it has synced or is down. With a tab on screen it reads no phase.
    var autoSelectInputs: [AutoSelectInput] {
        let launching = selection == nil
        return app.servers.map { s in
            AutoSelectInput(views: s.views.count, synced: launching && s.synced, down: launching && s.showsOffline)
        }
    }

    struct AutoSelectInput: Equatable {
        var views: Int
        var synced: Bool
        var down: Bool
    }

    /// A cold launch with a tab to show, in sidebar mode: the first root starts with a narrow
    /// window's drawer closed (`SidebarState.launchHold`). Decided once, from saved state, when
    /// the model is made, before anything is drawn; the first root takes it (`launchHoldTaken`),
    /// so a window made later, a scene the system rebuilt, starts as before.
    @ObservationIgnored var launchHold = false

    func launchHoldTaken() { launchHold = false }

    // MARK: Navigate Back and Forward

    /// The panes this window showed, for Navigate Back and Forward (`NavHistory`). Not saved: a
    /// launch starts it empty, as the Mac's server does after a restart.
    @ObservationIgnored private(set) var navHistory = NavHistory()
    @ObservationIgnored private var visitPending = false
    /// The place Navigate Back or Forward is opening, until its tab is selected: what changes
    /// before that (its pane set in `openPane`) is not a place of its own.
    @ObservationIgnored private var arriving: NavPlace?

    /// The tab on screen or the pane shown in it changed. Recorded once, after this turn: a tap
    /// that sets both the tab and its pane is one place, not two.
    func noteVisit() {
        guard !visitPending else { return }
        visitPending = true
        Task { @MainActor [weak self] in self?.recordVisit() }
    }

    private func recordVisit() {
        visitPending = false
        if let a = arriving {
            guard selection == Selection(serverID: a.serverID, sessionID: a.sessionID, windowID: a.windowID) else { return }
            arriving = nil
        }
        guard let place = currentPlace else { return }
        navHistory.visit(place)
    }

    /// The pane on screen, as the tab shows it.
    var currentPlace: NavPlace? {
        guard let sel = selection, let w = app.server(sel.serverID)?.views[sel.sessionID]?.window(sel.windowID) else { return nil }
        return NavPlace(serverID: sel.serverID, sessionID: sel.sessionID, windowID: sel.windowID,
                        blockID: ActivePane.of(w, phone: app.focusedPane[w.id]))
    }

    /// Whether a place can be shown again: its tab is there, and its pane in it and not hidden.
    private func canShow(_ p: NavPlace) -> Bool {
        guard let w = app.server(p.serverID)?.views[p.sessionID]?.window(p.windowID) else { return false }
        guard let b = p.blockID else { return true }
        return w.allBlocks.contains { $0.id == b } && !w.isHidden(b)
    }

    func canNavigate(back: Bool) -> Bool {
        back ? navHistory.canGoBack(where: canShow) : navHistory.canGoForward(where: canShow)
    }

    /// Navigate Back (`client.navigate.back`) or Forward: shows the place as Go to Anything shows
    /// a pane (`openPane`). False when there is nowhere to go.
    @discardableResult
    func navigate(back: Bool) -> Bool {
        // A move of this turn is recorded first, so Back leaves from where the phone is.
        if visitPending { recordVisit() }
        guard let p = back ? navHistory.back(where: canShow) : navHistory.forward(where: canShow),
              let s = app.server(p.serverID) else { return false }
        arriving = p
        openPane(s, session: p.sessionID, window: p.windowID, block: p.blockID)
        return true
    }

    /// A tab went to another session: its places name that one.
    func placesMoved(_ m: TabMoves.Move, on server: ServerConnection) {
        navHistory.moved(window: m.window, server: server.id, from: m.from, to: m.to)
    }

    // MARK: Sheets and covers

    var showSettings = false
    /// The page Settings opens at next; Settings clears it.
    var settingsStart: SettingsPage?

    func openSettings(at page: SettingsPage) {
        settingsStart = page
        showSettings = true
    }

    /// The Agents sheet is up (`AgentsSheet`): the sidebar's Agents list, for a layout without
    /// the sidebar. Open it with `showAgents()`.
    var agentsShown = false

    /// Shows every agent in a sheet: the same list, order and actions as the sidebar's Agents
    /// mode. For callers with no sidebar to show it in (tab mode's session menu, ⌘., the board's
    /// "+K more"); the sidebar keeps its own Agents mode. Does nothing while Settings or the
    /// scanner is up, which would hold the one sheet the root can show.
    func showAgents() {
        guard !showSettings, !showPairing, newTask == nil else { return }
        agentsShown = true
    }

    /// The machine whose ports are up in a sheet (`PortsSheet`), for tab mode, where no sidebar
    /// header holds them. Open it with `showPorts(_:)`.
    var portsShown: UUID?

    /// Shows a machine's ports in a sheet: the list its sidebar header opens. Does nothing while
    /// another sheet or the scanner is up, which would hold the one sheet the root can show.
    func showPorts(_ id: UUID) {
        guard !showSettings, !showPairing, !agentsShown, newTask == nil, app.server(id) != nil else { return }
        portsShown = id
    }

    /// The New Task sheet while it is up. Open it with `showNewTask()`, and close it with
    /// `closeNewTask()`, which keeps its message.
    var newTask: NewTaskModel?
    /// The card that asks about an action a control, a widget or a shortcut named. `openAction` shows it.
    var runAction: RunActionModel?
    /// A link to an action that waits for the screen to be free.
    @ObservationIgnored var actionHeld: Task<Void, Never>?
    /// Whether something is on the screen that the card can't come over. Tests put their own.
    @ObservationIgnored lazy var actionCovered: @MainActor () -> Bool = { [weak self] in self?.screenTaken ?? true }

    /// One of the root's sheets or the scanner is up.
    var sheetUp: Bool {
        showSettings || showPairing || agentsShown || portsShown != nil || newTask != nil || runAction != nil
    }

    /// Puts away what covers the tab, so one that was asked for shows. New Task keeps its message.
    func closeSheets() {
        showSettings = false
        agentsShown = false
        portsShown = nil
        showPairing = false
        closeNewTask()
        if let card = runAction, !card.aside { card.close() }
        putAway = ScreenInspector.dismissModals(over: uiWindow)
    }

    /// What `closeSheets` sent away last. It may still be on its way up, and goes after that.
    @ObservationIgnored private weak var putAway: UIViewController?

    /// A sheet is on its way off the screen, or will be: nothing may be presented yet, or it goes with it.
    var sheetLeaving: Bool {
        guard let up = uiWindow?.rootViewController?.presentedViewController else { return false }
        return up.isBeingDismissed || up === putAway
    }

    /// The agent board covers the tab (`TentBoard`). Toasts stay away meanwhile.
    var boardShown = false
    /// The palette while it is open (Go to Anything, Change Session, the commands); nil closed.
    var goTo: GoToModel?

    /// The "Pair via QR Code" scanner, opened from the screen shown when there are no servers.
    var showPairing = false
    /// A full-screen cover of the root's is up: pairing or an install. The panes under it get no
    /// sign of it from UIKit (`TerminalHost.underCover`), so a new cover there goes in here.
    var coverShown: Bool { showPairing || installShown }
    /// Something of the app's lies over the tab's panes, or over some of them.
    var isCovered: Bool { sheetUp || screenTaken || guide != nil || drawerUp || boardShown }
    /// An install's sheet is up, in this window.
    var installShown: Bool { app.helperSetup.active != nil && app.setupWindow === self }
    /// A computer picked from the sidebar's known hosts: the scanner opens straight at its check.
    var pairingStart: PairingStart?
    /// Connect with SSH: the pairing sheet opens at its first page instead of the camera.
    var sshStart: SSHModel.Start?
    /// Connect with SSH as it is open here, to end with the window (`AppModel.windowClosed`).
    @ObservationIgnored weak var sshSetup: SSHModel?
    /// The setup of root commands as it is open here, to end with the window too.
    @ObservationIgnored weak var rootSetup: RootSetup?

    struct PairingStart: Equatable {
        var candidate: PairingCode.Candidate
        var name: String
        /// The sample computer's code was typed (`SampleComputer.code`).
        var sample = false
    }

    /// Opens the pairing flow at an address, as if its code had been scanned: the check, the
    /// identity card, Add & Open. `name` is the card's starting name (the host's label); without one
    /// it comes from the address. Does nothing for an address that isn't an https server address.
    /// `guessed`: the address was worked out (`PairingCode.candidate`), so a failed check says to
    /// pair with a code and never offers to add it.
    func startPairing(prefilled address: URL, name: String? = nil, guessed: Bool = false) {
        guard let url = PairingCode.address(from: address.absoluteString) else { return }
        pairingStart = PairingStart(candidate: PairingCode.Candidate(url: url, guessed: guessed),
                                    name: name ?? ServerConfig.name(for: url))
        showPairing = true
    }

    /// The same flow for an address typed in Settings → Add Computer, whose own pairing sheet
    /// presents it there (Settings is up, so the root's can't). Typed, so it may be http, and
    /// it is never `guessed`: a failed check keeps its offers. A blank name comes from the address.
    func preparePairing(typed url: URL, name: String) {
        let typed = name.trimmingCharacters(in: .whitespaces)
        pairingStart = PairingStart(candidate: PairingCode.Candidate(url: url, guessed: false, typed: true),
                                    name: typed.isEmpty ? ServerConfig.name(for: url) : typed)
    }

    /// Opens Connect with SSH over the app.
    func connectSSH(_ start: SSHModel.Start) {
        sshStart = start
        showPairing = true
    }

    /// The sample computer's code, typed in Settings → Add Computer or opened as a link: its card,
    /// as if scanned.
    func prepareSamplePairing() {
        let url = URL(string: SampleComputer.config.url)!
        pairingStart = PairingStart(candidate: PairingCode.Candidate(url: url, guessed: false),
                                    name: SampleComputer.name, sample: true)
    }

    /// The setup guide while it covers the app (`OnboardingCover`), and where it starts: the
    /// welcome on a first run, the checklist from Setup Guide. Nil the rest of the time.
    var guide: OnboardingStart?

    /// Setup Guide (the empty state, Settings → About): the checklist, over the app.
    func openGuide() {
        showSettings = false
        guide = .checklist
    }

    /// Not Now, or a computer was added: the guide goes, and the first run is over for good.
    func closeGuide() {
        guide = nil
        if !app.prefs.onboardingDone { app.prefs.onboardingDone = true }
    }
}
