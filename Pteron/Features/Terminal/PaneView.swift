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
        if let pool, let host = pool.host(for: key) {
            let c = Container(host, key: key, pool: pool, windowPanes: windowPanes)
            connect(c)
            pool.attach(c)
            // A root that may not have the pane changes nothing about it either.
            if c.mayTake { apply(host) }
            return c
        }
        let p = prefs
        let block = server.blockInfo(session: sessionID, block: blockID)
        let stream = TerminalStream(control: server.control, sessionID: sessionID, blockID: blockID, creator: block?.creator ?? "",
                                    echoGate: server.echoGate, syncCalls: server.syncCalls)
        stream.showsNotices(computer: server.config.name, keymap: server.keymap)
        // Where the server moves tabs, a close may be another client's move (docs/terminal.md,
        // A tab that moves).
        stream.closesMayBeMoves = { [weak server] in server?.capabilities.paneSupport.has(.transferTab) == true }
        let host = TerminalHost(stream: stream, sizing: p.sizing, face: model?.fonts.face, waitsForFont: model?.fonts.waiting ?? false,
                                fontSize: p.fontSize, theme: prefs.theme(for: scheme))
        host.keymap = server.keymap
        // Nobody knows while the connection is down, except that cellular is slow.
        host.early.linkIsSlow = { [weak server] in
            guard let control = server?.control else { return nil }
            if control.linkIsSlow { return true }
            // Quick answers on cellular say nothing of how much it carries: the pane sees whether its history is late.
            return control.state == .connected && !control.onExpensivePath ? false : nil
        }
        // Read when the pane checks its fit (`TerminalHost.checkFit`), never per frame.
        // Through the session the stream goes through now: a tab can move to another session.
        host.blockOwner = { [weak server, weak stream, blockID] in
            guard let stream else { return nil }
            return server?.views[stream.sessionID]?.windowContaining(block: blockID)?.block(blockID)?.owner
        }
        // The connection log's lines about this pane go the way the connection's own notes do.
        host.note = { [weak server] in server?.control.onNote?($0) }
        // For as long as the host lives: a parked pane still hears who has it. Again after its
        // tab moved (`TerminalHost.moved(to:)`): one observer for the pane, never two.
        let observe: @MainActor (TerminalHost) -> Void = { [weak server, blockID] host in
            guard let server else { return }
            server.ownerChanges.observe(block: blockID) { [weak host] change in
                guard let host else { return false }
                host.ownerChanged(change)
                return true
            }
            // The keyboard's aids follow the program in front (`TypingAids`), told only when they change.
            host.term.wantTypingAids(TypingAids.for(server.currentMeta(blockID)))
            server.typingAids.observe(block: blockID) { [weak host] aids in
                guard let host else { return false }
                host.term.wantTypingAids(aids)
                return true
            }
        }
        observe(host)
        host.reobserve = { [weak server, weak host, blockID] in
            guard let server, let host else { return }
            server.ownerChanges.forget(block: blockID)
            server.typingAids.forget(block: blockID)
            observe(host)
        }
        // Read for each key while predicted echo is on (a slow link), never otherwise.
        host.echoContext = { [weak server, blockID] in server?.echoContext(blockID) ?? (nil, false, nil) }
        // Read when compose opens: what its empty field says.
        host.composeContext = { [weak server, blockID] in
            let meta = server?.meta[blockID]
            return (agent: meta?.agentKind, program: meta?.foreground, pwd: meta?.pwd)
        }
        host.composeAgent = { [weak server, blockID] in server?.agent(in: blockID) }
        if let pool {
            host.composeSlot = pool.composeSlots.slot(for: key)
            // The key the pane has at the tap: its tab may have moved.
            host.onQuote = { [weak model, weak pool, weak host] text in
                guard let host, let key = pool?.key(of: host) else { return }
                model?.compose.add(DraftItem(pieces: [.quote(text)]), to: key, show: .open)
            }
        }
        if let model { host.messages = PaneMessages(model: model, server: server, sessionID: sessionID, blockID: blockID) }
        // A file viewer or a plugin's pane has no program to send a file to: no attach key, no drops.
        if block?.isShell != false { host.files = PaneFiles(server: server, sessionID: sessionID, blockID: blockID) }
        // The window that shows the pane, which may be another than the one it was made in.
        let place: @MainActor () -> WindowModel? = { [weak host, weak appWindow] in host?.windowPanes?.appWindow ?? appWindow }
        if block?.isShell == false {
            host.blockActions = PaneBlockActions(server: server, sessionID: sessionID, blockID: blockID) { [id = server.id, sessionID, blockID] a in
                place()?.palette.runServer(id, name: a.name, args: nil, title: a.title,
                                             target: GoToTarget(serverID: id, sessionID: sessionID, windowID: "", blockID: blockID))
            }
        }
        host.share = PaneShare(server: server, sessionID: sessionID, blockID: blockID)
        host.changes = PaneChanges(server: server, sessionID: sessionID, blockID: blockID, compose: model?.compose)
        host.ports = PanePorts(server: server, sessionID: sessionID, blockID: blockID)
        host.ports?.typed = { [weak model] text, browser in model?.ports.go(text, from: browser) }
        #if DEBUG
        host.ports?.testModel = model
        #endif
        host.ports?.shared = { [weak model, weak server, blockID] link in
            guard let model, let server else { return nil }
            return await model.ports.existingShare(server, block: blockID, link)
        }
        host.ports?.outside = { [weak model, weak server, blockID] port in
            guard let model, let server else { return nil }
            return model.ports.outside(server, block: blockID, port: port)
        }
        host.ports?.markup = { [weak model, weak server, blockID] in
            guard let model, let server else { return nil }
            return model.ports.markup(server, block: blockID)
        }
        host.onUse = { [weak model] in
            model?.awake.acted()
            // The key bar and the software keyboard are no touch in the window.
            place()?.used()
        }
        host.onInView = { [weak model, id = server.id, blockID] on in
            model?.awake.pane(.init(server: id, block: blockID), inView: on)
        }
        if appWindow != nil {
            // App-level commands from this pane (hardware keyboard shortcuts, two-finger tap). A pane off
            // screen keeps it, for a late answer that asks for one: it holds no view, and the window weakly.
            host.onCommand = { place()?.perform($0) }
            host.onServerRun = { [weak server, blockID] name, title in
                guard let center = place()?.palette, let server else { return nil }
                return center.keyRun(server, block: blockID, action: name, title: title)
            }
            host.beforeServerRun = { [weak server] in
                if let center = place()?.palette, let server { await center.clearTheWay(server) }
            }
        }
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
        let host: TerminalHost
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

        func adopt() {
            guard !owns else { return }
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
            pool?.show(key)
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
/// closes (`keep`). Owned by `AppModel`, one for the app, so a pane has one host, stream and fit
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
    /// The panes off screen that are kept, in the order they left it, oldest first.
    @ObservationIgnored private var left: [Key] = []
    var parked: [Key] { left.filter { hosts[$0]?.isParked == true } }
    /// Those whose streams run on (`WarmPolicy`).
    var warm: [Key] { left.filter { hosts[$0]?.isWarm == true } }
    @ObservationIgnored private var share = WarmShare<Key>()
    /// The network is cellular or a hotspot. `ParkWatcher` says; tests put their own here.
    @ObservationIgnored var expensiveNetwork: () -> Bool = { false }
    /// Low Power Mode and the thermal state. Tests put their own here.
    @ObservationIgnored var power: () -> (lowPower: Bool, hot: Bool) = {
        let p = ProcessInfo.processInfo
        return (p.isLowPowerModeEnabled, p.thermalState == .serious || p.thermalState == .critical)
    }
    /// Whether a window of the app has the pane's tab selected, whether or not it shows now (`AppModel`).
    @ObservationIgnored var isSelected: (Key) -> Bool = { _ in false }
    /// What decides how many panes may be warm right now.
    private var facts: WarmPolicy.Facts {
        let p = power()
        return WarmPolicy.Facts(foreground: backgroundedAt == nil, lowPower: p.lowPower, hot: p.hot, expensive: expensiveNetwork())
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
        observe(UIApplication.didReceiveMemoryWarningNotification) { $0.evictParked() }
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
    }

    /// Lets the panes off screen go, parked and warm: all of them, or those `stale` says have
    /// nowhere to come back to.
    func evictParked(where stale: (Key) -> Bool = { _ in true }) {
        for key in left where stale(key) { hosts[key]?.evict() }
    }

    /// Undo Close brought panes back on a server (`client.undo_close`): their blocks have their
    /// old IDs, and a pane kept off screen since the close holds a stream the close ended. Each
    /// such pane that no window shows is let go, so the pane opens a fresh stream when it shows.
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
    /// panes keeps its host, screen, history, place among those off screen and compose
    /// draft under the new session's key, so the tab shows in its new session with the same
    /// terminals, and its stream opens again through the new session once
    /// (`TerminalHost.moved(to:)`).
    func moved(server: UUID, blocks: [String], from: String, to: String) {
        for b in blocks {
            let old = Key(server: server, session: from, block: b), new = Key(server: server, session: to, block: b)
            composeSlots.rekey(old, to: new)
            guard let host = hosts.removeValue(forKey: old) else { continue }
            // A host the new key already has (none, unless a view of the destination showed the
            // pane before this) gives way to the one with the screen.
            if let other = hosts[new], other !== host { other.evict() }
            let boxes = containers.removeValue(forKey: old) ?? []
            for w in boxes { w.c?.key = new }
            containers[new, default: []].append(contentsOf: boxes)
            left = left.map { $0 == old ? new : $0 }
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

    /// A pane has been off screen for its settle time: it stays warm if the phone has no reason to
    /// save, and the warm panes over the limit park.
    private func didLeave(_ key: Key) {
        guard let host = hosts[key] else { return }
        // Its computer was removed or its session closed before it settled: there is nothing to come
        // back to. Which computer is selected doesn't count here: going back at once finds the pane.
        if let known, ParkPolicy.isStale(server: key.server, session: key.session, selected: [],
                                         servers: known.servers, sessions: known.sessions) { return host.evict() }
        // Its load ended as it left (`endLoad`).
        if host.isParked { return host.hasScreen ? trim() : host.evict() }
        if anotherWaits(besides: key), endLoad(host, key) { return }
        guard WarmPolicy.limit(facts) > 0 else { return host.park() }
        left.removeAll { $0 == key }
        left.append(key)
        host.warm()
        settleWarm()
        trim()
    }

    // MARK: A load nobody waits for

    /// A pane that came on screen is about to dial for its history. On a link measured slow no pane that was left
    /// goes on loading beside it: the first screen would come several times later.
    private func opening(_ key: Key) {
        guard let host = hosts[key], host.window != nil, host.stream.control.linkIsMeasuredSlow else { return }
        for (other, host) in hosts where other.server == key.server { endLoad(host, other) }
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
    private func endLoad(_ host: TerminalHost, _ key: Key) -> Bool {
        guard host.window == nil, host.stream.loadsHistory, !isSelected(key) else { return false }
        host.park()
        if !host.hasScreen, !host.isSettling { host.evict() }
        return true
    }

    /// Parks the warm panes over the limit, which may have fallen to none (the background, Low Power Mode, a hot phone),
    /// and of those beyond the first the ones whose stream was lost, or would take one more channel of a computer's one
    /// SSH connection. Also called when a network change may have left fewer first ones.
    func settleWarm() {
        let facts = facts
        for (place, key) in warm.reversed().enumerated() where place >= WarmPolicy.first(facts) || WarmPolicy.limit(facts) == 0 {
            guard let host = hosts[key] else { continue }
            if place >= WarmPolicy.limit(facts) || !host.stream.isLive || SSHAddress.isSSH(host.stream.control.address) { host.park() }
        }
    }

    /// A warm pane wrote something. The first may; the others share what a slow or paid link has left for them.
    private func wrote(_ count: Int, _ key: Key) {
        guard let host = hosts[key], expensiveNetwork() || host.stream.control.linkIsSlow else { return }
        let others = Array(warm.dropLast(WarmPolicy.first(facts)))
        guard others.contains(key), share.add(count, of: key, at: now()), let loudest = share.loudest(of: others) else { return }
        hosts[loudest]?.parkUnseen()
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
        if !left.contains(key) { left.append(key) }
        // One that may be back in a moment, or is let go then, takes no other pane's place (`didLeave`).
        if hosts[key]?.isSettling != true { trim() }
    }

    /// Keeps the panes off screen within `limits`, parked and warm together.
    private func trim() {
        for key in warm { hosts[key]?.measureKept() }
        let sized = left.map { (key: $0, bytes: hosts[$0]?.keptBytes ?? 0) }
        for old in ParkPolicy.evictions(sized, limits: limits) { hosts[old]?.evict() }
    }

    func host(for key: Key) -> TerminalHost? { hosts[key] }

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
            self.endLoad(host, key)
        }
        host.stream.onOpening = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host else { return }
            self.opening(key)
        }
        host.onUnparked = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host else { return }
            self.left.removeAll { $0 == key }
        }
        host.onWarmOutput = { [weak self, weak host] count in
            guard let self, let host, self.hosts[key] === host else { return }
            self.wrote(count, key)
        }
        host.onWarmLost = { [weak self] in self?.settleWarm() }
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
            self.containers[key] = nil
            self.unshown.remove(key)
            host.windowPanes?.drop(host, key: key)
            self.left.removeAll { $0 == key }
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

    /// The window of `panes` is back on screen: what its tab got meanwhile shows.
    func show(panesOf panes: WindowPanes) {
        for (key, boxes) in containers where boxes.contains(where: { $0.c?.windowPanes === panes }) { show(key) }
    }

    /// A container went away. If it showed the host, the host goes back to one that is left.
    func detach(_ c: PaneHostView.Container) {
        containers[c.key]?.removeAll { $0.c == nil || $0.c === c }
        guard c.owns else {
            if unshown.contains(c.key), live(c.key).isEmpty { hosts[c.key]?.evict() }
            return
        }
        if Self.target(live(c.key).filter(\.mayTake)) != nil {
            show(c.key)
        } else {
            c.host.scheduleStop()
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
            if let c = Self.target(live(key).filter(\.mayTake)) {
                unshown.remove(key)
                c.adopt()
            }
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
            // On a cellular network or a hotspot one pane less is among the first.
            .onChange(of: model.network?.snapshot.expensive ?? false, initial: true) { _, expensive in
                model.pool.expensiveNetwork = { expensive }
                model.pool.settleWarm()
            }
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
