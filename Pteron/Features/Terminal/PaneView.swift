import SwiftUI
import UIKit
import RexKit

/// One live terminal pane.
struct PaneView: View {
    let server: ServerConnection
    let sessionID: String
    let blockID: String
    let active: Bool
    let onFocus: () -> Void
    /// Horizontal swipe on the terminal: +1 = next pane, -1 = previous pane.
    var onSwipe: ((Int) -> Void)? = nil
    /// The pane's size with the software keyboard down, when the layout knows it
    /// (`TerminalHost.setRestSize`).
    var restSize: CGSize? = nil
    /// The bottom a float sheet leaves below the screen (`TerminalHost.setSheetCover`).
    var sheetCover: CGFloat = 0

    @Environment(Prefs.self) private var prefs

    var body: some View {
        if let b = server.blockInfo(session: sessionID, block: blockID), !server.drawsAsTerminal(b) {
            // No host: no stream is opened and no size claimed.
            NoTerminalPane(onFocus: onFocus, onSwipe: onSwipe)
        } else {
            PaneHostView(server: server, sessionID: sessionID, blockID: blockID, active: active,
                         onFocus: onFocus, onSwipe: onSwipe, restSize: restSize, sheetCover: sheetCover)
                .overlay(alignment: .top) { LinkNoticeSlot(serverID: server.id, blockID: blockID) }
        }
    }
}

/// SwiftUI wrapper for the UIKit terminal host.
struct PaneHostView: UIViewRepresentable {
    let server: ServerConnection
    let sessionID: String
    let blockID: String
    let active: Bool
    let onFocus: () -> Void
    var onSwipe: ((Int) -> Void)?
    var restSize: CGSize?
    var sheetCover: CGFloat = 0

    @Environment(\.colorScheme) private var scheme
    @Environment(Prefs.self) private var prefs
    @Environment(AppModel.self) private var model: AppModel?
    @Environment(WindowModel.self) private var appWindow: WindowModel?
    @Environment(TerminalHostPool.self) private var pool: TerminalHostPool?
    @Environment(WindowPanes.self) private var windowPanes: WindowPanes?
    @Environment(\.verticalBarColumn) private var barColumn
    @Environment(\.division) private var division
    @Environment(\.rootOrigin) private var rootOrigin
    @Environment(\.handleStrips) private var handleStrips
    @Environment(\.tabCovered) private var tabCovered

    func makeUIView(context: Context) -> Container {
        let key = TerminalHostPool.Key(server: server.id, session: sessionID, block: blockID)
        // A fold or unfold rebuilt the layout: take over the pane's live host instead of starting over.
        if let pool, let host = pool.hostToShow(for: key) {
            let c = Container(host, key: key, pool: pool, windowPanes: windowPanes)
            connect(c)
            pool.attach(c)
            // A root that may not have the pane changes nothing about it either, nor does a view in no window about one
            // that nobody has seen.
            if c.mayTake, !host.isAhead { apply(host) }
            return c
        }
        let host = HostFactory(server: server, sessionID: sessionID, blockID: blockID, model: model, pool: pool, prefs: prefs,
                               theme: prefs.theme(for: scheme), appWindow: appWindow).make(ahead: false)
        apply(host)
        let c = Container(host, key: key, pool: pool, windowPanes: windowPanes)
        connect(c)
        if let pool {
            pool.add(host, for: key)
            pool.attach(c)
        } else {
            c.adopt()
        }
        return c
    }

    func updateUIView(_ c: Container, context: Context) {
        connect(c)
        // A newer PaneView shows this host now, or a newer root; this one is on its way out.
        guard c.owns, !c.retired else { return }
        apply(c.host)
    }

    private func connect(_ c: Container) {
        c.onFocus = onFocus
        c.onSwipe = onSwipe
        c.applyLate = { apply($0) }
        c.giveCallbacks()
    }

    private func apply(_ host: TerminalHost) {
        let p = prefs
        let theme = prefs.theme(for: scheme)
        if host.theme != theme { host.applyTheme(theme) }
        host.setFont(face: model?.fonts.face, size: p.fontSize)
        // After the font: the size asked for when the wait ends is the one that fits it.
        host.waitsForFont = model?.fonts.waiting ?? false
        host.setSizing(p.sizing)
        host.setRestSize(restSize)
        host.setSheetCover(sheetCover)
        // Under the palette no pane is the front pane (`PaneFront`). Set before `isActive`
        // and told after it, so a palette that closes onto another pane is one change.
        host.underPalette = appWindow?.goTo != nil
        host.underCover = tabCovered || appWindow?.coverShown == true
        // Before `isActive` too, so a pane under the setup guide never asks for the keyboard.
        host.setUnderGuide(appWindow?.guide != nil)
        host.isActive = active
        host.refreshProgramFocus()
        host.handleStrips = handleStrips
        // After a reconnect the server is asked again whether it takes files.
        if server.phase == .online { host.refreshFiles() }
        host.composeWaits()
        let crease = division.flatMap { $0.isVertical ? $0.frame.offsetBy(dx: rootOrigin.x, dy: rootOrigin.y) : nil }
        host.setKeyBarSurroundings(barColumn: barColumn, crease: crease)
    }

    static func dismantleUIView(_ c: Container, coordinator: ()) {
        if let pool = c.pool {
            pool.detach(c)
        } else {
            c.host.scheduleStop()
        }
    }

    /// Each PaneView gets its own container; the host moves between containers. SwiftUI may build a
    /// view and drop it again while it swaps layouts, and may tear an old container down after a new
    /// one took the host; neither may take the host from the container on screen.
    final class Container: UIView {
        private(set) var host: TerminalHost
        /// The pane's key in the pool; a new session's when the pane's tab moves (`TerminalHostPool.moved`).
        var key: TerminalHostPool.Key
        weak var pool: TerminalHostPool?
        /// The window this container is made for: the host becomes that window's with it.
        private(set) weak var windowPanes: WindowPanes?
        /// What the view does on a tap and a swipe. They hold the view, and with it the app, which
        /// owns the pool: the host has them only from here, and gives them up once it has settled
        /// off screen (`TerminalHost.settledOffScreen`).
        var onFocus: (() -> Void)?
        var onSwipe: ((Int) -> Void)?
        /// Tells the host what the view wants of it, for a container that could take it only later.
        var applyLate: ((TerminalHost) -> Void)?
        private var waited = false

        init(_ host: TerminalHost, key: TerminalHostPool.Key, pool: TerminalHostPool?, windowPanes: WindowPanes? = nil) {
            self.host = host
            self.key = key
            self.pool = pool
            self.windowPanes = windowPanes
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError() }

        /// This container shows the host now.
        var owns: Bool { host.superview === self }

        /// Whether its root may have the pane now (`WindowPanes.mayTake`).
        var mayTake: Bool { windowPanes?.mayTake(inWindow: window != nil) ?? true }
        var retired: Bool { windowPanes?.retired ?? false }

        /// It asked for the pane while its root might not have it.
        func waits() { waited = true }

        /// The pane has another terminal now than the one this view was made for.
        func follow(_ now: TerminalHost) {
            guard now !== host else { return }
            if owns { host.removeFromSuperview() }
            host = now
            waited = true
        }

        func adopt() {
            // It may have left the window's panes with the pool (`TerminalHostPool.show`).
            guard !owns else { windowPanes?.take(host, key: key); return }
            // UIKit takes the keyboard from a view it moves; the host takes it back where it lands.
            host.noteKeyboardBeforeMove()
            windowPanes?.take(host, key: key)
            host.frame = bounds
            addSubview(host)
            giveCallbacks()
            if waited {
                waited = false
                applyLate?(host)
            }
        }

        /// Also when this container comes back into a window with the host still in it, as after a
        /// full-screen cover: SwiftUI may have nothing to update then.
        func giveCallbacks() {
            guard owns, window != nil else { return }
            host.onFocus = onFocus
            host.onSwipe = onSwipe
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            pool?.enters(self)
            giveCallbacks()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if owns { host.frame = bounds }
        }
    }
}

/// The terminal hosts: one per pane on screen, and the few that left it last. A fold or an unfold
/// swaps the layout's view tree (navigation stack, pages); the new `PaneView` takes the pane's host
/// from here, so the stream, the screen, the scroll position and the keyboard carry over instead
/// of reconnecting. The newest container shows the host; when it goes, the host moves back to the
/// newest one left, and with none left it parks once it has been off screen for half a second
/// (`TerminalHost.scheduleStop`).
///
/// **The park.** A parked host keeps its screen and its place in the stream, and nothing that
/// costs: no socket, no drawables, no timer (`TerminalHost.park`). A pane the user comes back to
/// is then on screen in its first frame, and its stream resumes with only what it missed. The
/// pool keeps the `limits.count` panes parked last, within `limits.bytes` of terminal memory,
/// and lets the oldest go first (`ParkPolicy`). All of them go on a memory warning, when the app
/// comes back after `limits.backgroundLife`, and when their server is left or their session
/// closes (`keep`), but for one that somebody is on the way to (`isAwaited`). A view keeps the host it has, and the pane starts
/// again in it as the view comes into a window (`show`). Owned by `AppModel`, one for the app, so a pane has one host, stream and fit
/// claim whatever root shows it. What belongs to a window about its panes is `WindowPanes`'s.
@MainActor
@Observable
final class TerminalHostPool {
    struct Key: Hashable {
        var server: UUID
        var session: String
        var block: String
    }

    private final class Weak {
        weak var c: PaneHostView.Container?
        init(_ c: PaneHostView.Container) { self.c = c }
    }

    @ObservationIgnored private var hosts: [Key: TerminalHost] = [:]
    /// The claims of panes that were let go and are not through (`FitClaim.isReleasing`), by pane in whichever session,
    /// and the connection each is on.
    @ObservationIgnored private var releasing: [Key: (claim: FitClaim, control: RexControl)] = [:]
    /// Each pane's compose, open or not, and its draft, whether or not the pane has a host
    /// (`ComposeIntake`'s).
    @ObservationIgnored let composeSlots: ComposeSlots
    /// Whose turn it is to show an early picture.
    @ObservationIgnored private let pictureTurn = EarlyPictureTurn()
    @ObservationIgnored private var containers: [Key: [Weak]] = [:]
    /// The parked panes, oldest first.
    @ObservationIgnored private(set) var parked: [Key] = []
    /// The warm panes, oldest first: off screen with their streams running (`WarmPolicy`).
    @ObservationIgnored private(set) var warm: [Key] = []
    /// The network is cellular or a hotspot. `ParkWatcher` says; tests put their own here.
    @ObservationIgnored var expensiveNetwork: () -> Bool = { false }
    /// Low Power Mode and the thermal state. Tests put their own here.
    @ObservationIgnored var power: () -> (lowPower: Bool, hot: Bool) = {
        let p = ProcessInfo.processInfo
        return (p.isLowPowerModeEnabled, p.thermalState == .serious || p.thermalState == .critical)
    }
    /// Whether a window of the app has the pane's tab selected, whether or not it shows now (`AppModel`). Nil where
    /// nobody can say which tab that is.
    @ObservationIgnored var isSelected: (Key) -> Bool? = { _ in false }
    /// The app is not in the background.
    var inFront: Bool { backgroundedAt == nil }
    /// How many panes may be warm right now.
    private var warmLimit: Int {
        let p = power()
        return WarmPolicy.limit(WarmPolicy.Facts(foreground: backgroundedAt == nil, lowPower: p.lowPower, hot: p.hot,
                                                 expensive: expensiveNetwork()))
    }
    /// The computers of the app and the sessions of those online, as `keep` last heard them. Nil:
    /// not told yet.
    @ObservationIgnored private var known: (servers: Set<UUID>, sessions: [UUID: Set<String>])?
    @ObservationIgnored var limits = ParkLimits()
    /// The clock the time in the background is read from. Tests put their own here.
    @ObservationIgnored var now: () -> CFTimeInterval = { CACurrentMediaTime() }
    @ObservationIgnored private var backgroundedAt: CFTimeInterval?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(composeSlots: ComposeSlots = ComposeSlots()) {
        self.composeSlots = composeSlots
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ body: @escaping @MainActor (TerminalHostPool) -> Void) {
            // Never removed: the pool lives as long as the app, and the closure holds it weakly.
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { body(self) } }
            })
        }
        observe(UIApplication.didReceiveMemoryWarningNotification) {
            $0.onPressure?()
            $0.evictParked()
        }
        observe(UIApplication.didEnterBackgroundNotification) {
            $0.backgroundedAt = $0.now()
            $0.settleWarm()
        }
        observe(.NSProcessInfoPowerStateDidChange) { $0.settleWarm() }
        observe(ProcessInfo.thermalStateDidChangeNotification) { $0.settleWarm() }
        observe(UIApplication.willEnterForegroundNotification) { $0.cameBack() }
    }

    /// Where a pane's host is now.
    func key(of host: TerminalHost) -> Key? { hosts.first { $0.value === host }?.key }

    /// Back in the foreground: after long enough away, the parked panes are let go.
    func cameBack() {
        guard let since = backgroundedAt else { return }
        backgroundedAt = nil
        if ParkPolicy.expired(awayFor: now() - since, limits: limits) { evictParked() }
        onNews?()
    }

    /// Somebody went to the pane's tab, in whichever window, and its view isn't in the window yet. Not one that left the
    /// window with its tab selected, as under a full-screen cover.
    private func isAwaited(_ key: Key) -> Bool { hosts[key]?.leftCovered == false && isSelected(key) == true }

    /// A window goes to a tab.
    func goesToTab() {
        for host in hosts.values { host.leftCovered = false }
        onShows?()
    }

    /// The one way a terminal that is still good goes. False if somebody is on the way to it.
    @discardableResult
    private func letGo(_ key: Key) -> Bool {
        guard let host = hosts[key], !isAwaited(key) else { return false }
        host.evict()
        return true
    }

    /// Lets the panes off screen go, parked and warm: all of them, or those `stale` says have
    /// nowhere to come back to.
    func evictParked(where stale: (Key) -> Bool = { _ in true }) {
        for key in Set(parked + warm + ahead) where stale(key) { letGo(key) }
    }

    /// Undo Close brought panes back on a server (`client.undo_close`): their blocks have their
    /// old IDs, and a pane kept off screen since the close holds a stream the close ended. Each
    /// such pane that no window shows is let go, so the pane opens a fresh stream when it shows
    /// (`show`, where a view kept it meanwhile).
    func dropClosedPanes(server: UUID) {
        for (key, host) in hosts where key.server == server && host.paneClosed {
            guard !live(key).contains(where: { $0.window != nil }) else { continue }
            host.evict()
        }
    }

    // MARK: A tab that moves to another session

    /// This iPhone is moving a tab whose panes are `blocks`: their streams wait for the move's end.
    func moving(server: UUID, blocks: [String]) {
        for (key, host) in hosts where key.server == server && blocks.contains(key.block) { host.moving() }
    }

    /// The move failed: the panes stay where they were.
    func moveFailed(server: UUID, blocks: [String]) {
        for (key, host) in hosts where key.server == server && blocks.contains(key.block) { host.moveFailed() }
    }

    /// A tab moved from session `from` to `to`, by this iPhone or another client. Each of its
    /// panes keeps its host, screen, history, place in the parked and warm lists and compose
    /// draft under the new session's key, so the tab shows in its new session with the same
    /// terminals, and its stream opens again through the new session once
    /// (`TerminalHost.moved(to:)`).
    func moved(server: UUID, blocks: [String], from: String, to: String) {
        for b in blocks {
            let old = Key(server: server, session: from, block: b), new = Key(server: server, session: to, block: b)
            composeSlots.rekey(old, to: new)
            let boxes = containers.removeValue(forKey: old) ?? []
            for w in boxes { w.c?.key = new }
            containers[new, default: []].append(contentsOf: boxes)
            guard let host = hosts.removeValue(forKey: old) else { continue }
            // A host the new key already has (none, unless a view of the destination showed the
            // pane before this) gives way to the one with the screen.
            if let other = hosts[new], other !== host { other.evict() }
            parked = parked.map { $0 == old ? new : $0 }
            warm = warm.map { $0 == old ? new : $0 }
            // Its callbacks name its key: added again under the new one. The vertical bar's Hide
            // Keyboard goes to the new key too.
            host.windowPanes?.hideKeyboard.set(old, shown: false)
            let shown = unshown.remove(old) == nil
            add(host, for: new)
            if shown { unshown.remove(new) }
            if host.barHidesKeyboard { host.windowPanes?.hideKeyboard.set(new, shown: true) }
            host.moved(to: to)
        }
    }

    /// A pane has been off screen for its settle time: it stays warm if the limit allows one
    /// more, and the warm panes over the limit park, oldest first.
    private func didLeave(_ key: Key) {
        guard let host = hosts[key] else { return }
        host.leftCovered = isSelected(key) == true
        // Its computer was removed or its session closed before it settled: there is nothing to come
        // back to. Which computer is selected doesn't count here: going back at once finds the pane.
        if let known, ParkPolicy.isStale(server: key.server, session: key.session, selected: [],
                                         servers: known.servers, sessions: known.sessions), letGo(key) { return }
        // Its load ended as it left (`endLoad`).
        if host.isParked {
            if host.hasScreen || !letGo(key) { trim() }
            return
        }
        if anotherWaits(besides: key), endLoad(key) { return }
        guard warmLimit > 0 else { return host.park() }
        warm.removeAll { $0 == key }
        warm.append(key)
        host.warm()
        settleWarm()
        trim()
    }

    // MARK: A load nobody waits for

    /// A pane that came on screen is about to dial for its history. On a link measured slow no pane that was left
    /// goes on loading beside it: the first screen would come several times later.
    private func opening(_ key: Key) {
        guard let host = hosts[key], host.window != nil else { return }
        onShows?()
        guard host.stream.control.linkIsMeasuredSlow else { return }
        for other in hosts.keys where other.server == key.server { endLoad(other) }
    }

    /// Whether another pane of the computer, on screen and on a link measured slow, has yet to get its first screen.
    private func anotherWaits(besides key: Key) -> Bool {
        hosts.contains { other, host in
            other != key && other.server == key.server && host.window != nil && host.stream.owesFirstScreen
                && host.stream.control.linkIsMeasuredSlow
        }
    }

    /// Ends the load of a pane that was left: off screen, with its tab selected in no window. A fold, a cover and a
    /// move between windows leave it selected. A load can't wait: what is on its way is lost with the socket. The
    /// pane parks, so its old screen and its claim's grace stay and input it held is said to be dropped; one that
    /// has no screen yet is let go, once it is sure that it stays away.
    @discardableResult
    private func endLoad(_ key: Key) -> Bool {
        guard let host = hosts[key], !host.isAhead, host.window == nil, host.stream.loadsHistory, isSelected(key) == false else { return false }
        host.park()
        if !host.hasScreen, !host.isSettling { letGo(key) }
        return true
    }

    /// Parks the warm panes over the limit, which may have fallen to none (the background, Low
    /// Power Mode, a hot phone) or to one (a cellular network). Also called when a network
    /// change may have lowered it.
    func settleWarm() {
        let limit = warmLimit
        if limit == 0 { for host in hosts.values where host.isAhead { host.park() } }
        while warm.count > limit, let oldest = warm.first {
            hosts[oldest]?.park()
            // `park` takes it off the list (`didPark`); a pane that is gone is taken off here.
            if warm.first == oldest { warm.removeFirst() }
        }
        onNews?()
    }

    /// What the app shows changed: parked panes of a server the user left in every window, of a server that is
    /// gone, and of a session that closed are let go (`ParkPolicy.isStale`).
    func keep(selected: Set<UUID>, servers: Set<UUID>, sessions: [UUID: Set<String>]) {
        known = (servers, sessions)
        // A connection that was ended doesn't come back, and its client is gone with it.
        releasing = releasing.filter { servers.contains($0.key.server) && $0.value.control.state != .idle }
        evictParked { key in
            ParkPolicy.isStale(server: key.server, session: key.session, selected: selected, servers: servers, sessions: sessions)
        }
    }

    private func didPark(_ key: Key) {
        warm.removeAll { $0 == key }
        parked.removeAll { $0 == key }
        parked.append(key)
        if let host = hosts[key], host.isAhead, !host.waitsAhead { return _ = letGo(key) }
        // One that may be back in a moment, or is let go then, takes no other pane's place (`didLeave`).
        if hosts[key]?.isSettling != true { trim() }
    }

    /// Keeps the panes off screen within `limits`. Those nobody has looked at yet go first, the least likely of them
    /// before the others, then the parked ones, which are older than the warm.
    private func trim() {
        let waiting = Set(ahead)
        let first = waiting.subtracting(aheadOrder) + aheadOrder.reversed().filter(waiting.contains)
        let rest = (parked + warm).filter { !waiting.contains($0) }
        let sized = (first + rest).map { (key: $0, bytes: hosts[$0]?.keptBytes ?? 0) }
        for old in ParkPolicy.evictions(sized, limits: limits) { letGo(old) }
    }

    /// The terminal of a pane that is or was on screen. One that is only loaded (`TerminalHost.isAhead`) is no pane the
    /// person could mean: whoever acts on a pane, or writes into its Compose, finds none.
    func host(for key: Key) -> TerminalHost? { hosts[key].flatMap { $0.isAhead ? nil : $0 } }

    /// The same for the view that is about to show it.
    func hostToShow(for key: Key) -> TerminalHost? { hosts[key] }

    // MARK: Panes loaded before they are opened

    /// The panes nobody has looked at or is on the way to, with their streams running or parked.
    var ahead: [Key] { hosts.filter { $0.value.isAhead && !isAwaited($0.key) }.map(\.key) }

    /// The likeliest to be opened first, as the one who loads them sees it (`TabsAhead`).
    @ObservationIgnored var aheadOrder: [Key] = []
    /// Somebody goes to a tab, or a pane comes on screen, whatever there was of it.
    @ObservationIgnored var onShows: (() -> Void)?
    /// Something changed that decides what may be loaded: a pane became current or fell behind, one went, or the phone's state.
    @ObservationIgnored var onNews: (() -> Void)?
    /// The stream of a pane ahead ended, and nobody here ended it.
    @ObservationIgnored var onEndedAhead: ((Key) -> Void)?
    /// The system wants memory back.
    @ObservationIgnored var onPressure: (() -> Void)?
    /// Bytes came for a pane ahead: output, or a part of its history.
    @ObservationIgnored var onUnseenBytes: ((Key, Int, _ output: Bool) -> Void)?

    /// The panes whose screens the person sees: in a window of a scene that is in front, also behind Control Center.
    var shown: [TerminalHost] {
        hosts.values.filter { host in
            guard let window = host.window, !host.isAhead else { return false }
            return window.windowScene.map { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive } ?? true
        }
    }

    /// How much room is left for panes off screen.
    var room: (panes: Int, bytes: Int) {
        let off = hosts.values.filter { $0.window == nil }
        return (limits.count - off.count, limits.bytes - off.reduce(0) { $0 + $1.keptBytes })
    }

    /// Ends the load of a pane nobody has looked at or is on the way to: the socket goes at once, not in order. True if
    /// that was so.
    @discardableResult
    func dropAhead(_ key: Key) -> Bool {
        guard let host = hosts[key], host.isAhead, !isAwaited(key) else { return false }
        host.park()
        letGo(key)
        return true
    }

    /// Loads a pane that no window shows. Nothing if it has a terminal already.
    func openAhead(_ key: Key, _ make: () -> TerminalHost) {
        guard hosts[key] == nil else { return }
        let host = make()
        add(host, for: key)
        // No view is on its way for it.
        unshown.remove(key)
        host.loadAhead()
    }

    /// Whether a container in a window shows the block, in whichever session its tab is.
    func isShown(server: UUID, block: String) -> Bool {
        containers.keys.contains { key in
            key.server == server && key.block == block && live(key).contains { $0.window != nil }
        }
    }

    /// The pane is on screen again, as when its container joins a window. For tests of what a
    /// pane keeps across a park, which have no view hierarchy to put it back into.
    func bringBack(_ key: Key) { hosts[key]?.cameBackOnScreen() }

    /// Changes when a host comes or goes. Only views that look a host up while they draw read it
    /// (`AttachMenuItem`), so a new pane redraws them and nothing else.
    private(set) var hostsChanged = 0

    /// The app is locked (`TerminalHost.setLocked`), and its cover hides the key bars, which
    /// live in the keyboard's window with Compose's text (`LockCover`). The panes made later too.
    @ObservationIgnored private var locked = false
    @ObservationIgnored private var keyBarsHidden = false

    func setLocked(_ on: Bool) {
        locked = on
        for host in hosts.values { host.setLocked(on) }
    }

    func setKeyBarsHidden(_ on: Bool) {
        keyBarsHidden = on
        for host in hosts.values { host.keyBarHidden = on }
    }

    func add(_ host: TerminalHost, for key: Key) {
        if hosts[key] !== host, host.superview == nil { unshown.insert(key) }
        hosts[key] = host
        hostsChanged &+= 1
        host.setLocked(locked)
        host.early.turn = pictureTurn
        host.keyBarHidden = keyBarsHidden
        host.takeOwedKeyboard = { [weak host] asked in host?.windowPanes?.takeOwed(key, asked: asked) }
        // A pane on its way out (its tab was left) loses the focus as the next one of its window gains it.
        host.onCameToFront = { [weak self, weak host] in
            guard let self, let host else { return }
            for other in self.hosts.values where other !== host && other.windowPanes === host.windowPanes { other.leftForAnother() }
        }
        host.anotherIsFront = { [weak self, weak host] in
            guard let self, let host else { return false }
            return self.hosts.values.contains { $0 !== host && $0.windowPanes === host.windowPanes && $0.isFrontPane }
        }
        host.onBarHidesKeyboard = { [weak host] shown in host?.windowPanes?.hideKeyboard.set(key, shown: shown) }
        host.canPark = true
        let pane = Key(server: key.server, session: "", block: key.block)
        // On another connection this phone is another client, which no release of the old one's touches.
        if let before = releasing[pane], before.control === host.stream.control { host.claim.follows(before.claim) }
        host.onParked = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host else { return }
            self.didPark(key)
        }
        host.onLeft = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host else { host?.park(); return }
            self.didLeave(key)
        }
        host.onOutOfWindow = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host, self.anotherWaits(besides: key) else { return }
            self.endLoad(key)
        }
        host.stream.onOpening = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host else { return }
            self.opening(key)
        }
        host.onFirstShown = { [weak self] in
            self?.hostsChanged &+= 1
            self?.onShows?()
        }
        host.onUnparked = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host else { return }
            self.parked.removeAll { $0 == key }
            self.warm.removeAll { $0 == key }
            self.onShows?()
        }
        host.onEndedAhead = { [weak self] in self?.onEndedAhead?(key) }
        host.onNews = { [weak self] in self?.onNews?() }
        host.onMeasured = { [weak self] in
            self?.trim()
            self?.onNews?()
        }
        host.onUnseenBytes = { [weak self] in self?.onUnseenBytes?(key, $0, $1) }
        host.onStopped = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host else { return }
            self.hosts[key] = nil
            self.hostsChanged &+= 1
            if host.claim.isReleasing {
                self.releasing[pane] = (host.claim, host.stream.control)
                host.claim.whenIdle { [weak self, weak claim = host.claim] in
                    if let self, self.releasing[pane]?.claim === claim { self.releasing[pane] = nil }
                }
            }
            self.onNews?()
            // A view keeps it, and the pane starts again there (`show`).
            if self.live(key).isEmpty { self.containers[key] = nil }
            self.unshown.remove(key)
            host.windowPanes?.drop(host, key: key)
            self.parked.removeAll { $0 == key }
            self.warm.removeAll { $0 == key }
        }
    }

    @ObservationIgnored private var showing: Set<Key> = []
    @ObservationIgnored private var showAgain: Set<Key> = []

    /// The panes no container has shown yet: made for a root that may not have them now.
    @ObservationIgnored private var unshown: Set<Key> = []

    /// A new container for the pane.
    func attach(_ c: PaneHostView.Container) {
        containers[c.key, default: []].removeAll { $0.c == nil || $0.c === c }
        containers[c.key, default: []].append(Weak(c))
        if !c.mayTake { c.waits() }
        show(c.key)
    }

    /// A container comes into a window.
    func enters(_ c: PaneHostView.Container) {
        if live(c.key).contains(where: { $0 === c }) { show(c.key) } else { attach(c) }
    }

    /// The window of `panes` is back on screen: what its tab got meanwhile shows.
    func show(panesOf panes: WindowPanes) {
        for (key, boxes) in containers where boxes.contains(where: { $0.c?.windowPanes === panes }) { show(key) }
    }

    /// A container went away. If it showed the host, the host goes back to one that is left.
    func detach(_ c: PaneHostView.Container) {
        let key = c.key
        containers[key]?.removeAll { $0.c == nil || $0.c === c }
        if Self.target(live(key).filter(\.mayTake)) != nil {
            if c.owns { show(key) }
            return
        }
        if c.owns { c.host.scheduleStop() }
        guard let host = hosts[key], host.window == nil, !live(key).contains(where: { !$0.retired }) else { return }
        if unshown.contains(key) {
            host.evict()
        } else if host.isAhead {
            onNews?()
        } else if anotherWaits(besides: key) {
            endLoad(key)
        }
    }

    private func live(_ key: Key) -> [PaneHostView.Container] { containers[key]?.compactMap(\.c) ?? [] }

    /// The container that shows the host: the newest one in a window, else the newest. SwiftUI
    /// builds containers it never puts on screen (to measure a transition, or for a layout it then
    /// drops) and doesn't always tear them down; one of those must not take the host from the
    /// container on screen, or the pane goes blank and loses the keyboard. Only containers whose
    /// root may have a pane are asked (`WindowPanes.mayTake`).
    static func target<C: UIView>(_ containers: [C]) -> C? {
        containers.last { $0.window != nil } ?? containers.last
    }

    /// Moves the pane's host to the container that should show it. Called for a new container and
    /// when one enters a window. Moving the host can make SwiftUI build more containers before the
    /// move returns; those wait for it to finish.
    func show(_ key: Key) {
        guard !showing.contains(key) else { showAgain.insert(key); return }
        showing.insert(key)
        defer { showing.remove(key) }
        repeat {
            showAgain.remove(key)
            guard let c = Self.target(live(key).filter(\.mayTake)) else { continue }
            // Nobody has seen it, and a view in no window may never be seen.
            if c.window == nil, c.host.isAhead { c.waits(); continue }
            // The pool may have let its terminal go meanwhile: that one is the pane's again and starts anew, unless the
            // pane got another.
            if let now = hosts[key] { c.follow(now) } else if c.window != nil { add(c.host, for: key) }
            unshown.remove(key)
            c.adopt()
        } while showAgain.contains(key)
    }
}

/// Tells the pool when parked panes have nowhere to come back to: the user left their server,
/// the server is gone, or their session closed. A view of no size that reads only the selection's
/// server and the session lists, so nothing else re-renders for it.
struct ParkWatcher: View {
    @Environment(AppModel.self) private var model

    private struct Facts: Equatable {
        /// The computers the app's windows have selected.
        var selected: Set<UUID>
        var servers: Set<UUID>
        /// The sessions of each server that is online.
        var sessions: [UUID: Set<String>]
        /// The servers whose sessions and tabs were read on this connection: a session missing
        /// there is gone, and its drafts go (`ComposeIntake.prune`).
        var synced: Set<UUID>
    }

    /// What decides which panes are loaded ahead, as far as no pane says it itself (`TabsAhead`).
    private struct Ahead: Equatable {
        var selection: Selection?
        var tabs: [String: String]
        var hides: Bool
        var lowData: Bool
        var online: Set<UUID>
    }

    var body: some View {
        let facts = Facts(selected: Set(model.windows.compactMap { $0.selection?.serverID }), servers: Set(model.servers.map(\.id)),
                          sessions: Dictionary(model.servers.filter { $0.phase == .online }.map { ($0.id, Set($0.sessions.map(\.id))) },
                                               uniquingKeysWith: { a, _ in a }),
                          synced: Set(model.servers.filter(\.synced).map(\.id)))
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            // `initial`: the pool outlives the root, and may hold panes from before it (old and new
            // are then the same).
            .onChange(of: facts, initial: true) { old, now in
                model.pool.keep(selected: now.selected, servers: now.servers, sessions: now.sessions)
                guard old != now else { return }
                model.compose.prune()
                model.messages.tidy()
            }
            // On a cellular network or a hotspot one pane less stays warm.
            .onChange(of: model.network?.snapshot.expensive ?? false, initial: true) { _, expensive in
                model.pool.expensiveNetwork = { expensive }
                model.pool.settleWarm()
            }
            .onChange(of: model.ahead.map { Ahead(selection: model.front.selection, tabs: $0.tabs(), hides: model.lock.hides,
                                                  lowData: model.network?.snapshot.constrained ?? false, online: Set(facts.sessions.keys)) },
                      initial: true) { model.ahead?.lookSoon() }
    }
}

extension TerminalStream {
    /// Where a pane's stream says what it could not do: a failure in the error style, and input
    /// the catch-up fence dropped in the neutral one, since nothing failed. An action is named as
    /// the palette names it, never by its id.
    func showsNotices(computer: String, keymap: KeymapStore?) {
        let title: (String) -> String = { [weak keymap] id in
            let t = keymap?.title(forAction: id) ?? id
            return t == id ? "the action" : t
        }
        onActionFailed = { Pteron.Notice.shared.show(Messages.stream($0, computer: computer, title: title)) }
        onFenceNotice = { Pteron.Notice.shared.show(Messages.stream($0, computer: computer, title: title), style: .neutral) }
    }
}
