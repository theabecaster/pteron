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
    /// App-level commands from this pane (hardware keyboard shortcuts, two-finger tap).
    /// Defaults to the environment's `WindowModel.perform(_:)`.
    var onCommand: ((RexCommand) -> Void)? = nil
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
                         onFocus: onFocus, onSwipe: onSwipe, onCommand: onCommand, restSize: restSize, sheetCover: sheetCover)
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
    var onCommand: ((RexCommand) -> Void)?
    var restSize: CGSize?
    var sheetCover: CGFloat = 0

    @Environment(\.colorScheme) private var scheme
    @Environment(Prefs.self) private var prefs
    @Environment(AppModel.self) private var model: AppModel?
    @Environment(WindowModel.self) private var appWindow: WindowModel?
    @Environment(TerminalHostPool.self) private var pool: TerminalHostPool?
    @Environment(\.verticalBarColumn) private var barColumn
    @Environment(\.division) private var division
    @Environment(\.rootOrigin) private var rootOrigin
    @Environment(\.handleStrips) private var handleStrips
    @Environment(\.tabCovered) private var tabCovered

    private var commandHandler: ((RexCommand) -> Void)? {
        if let onCommand { return onCommand }
        guard let appWindow else { return nil }
        return { [weak appWindow] in appWindow?.perform($0) }
    }

    func makeUIView(context: Context) -> Container {
        let key = TerminalHostPool.Key(server: server.id, session: sessionID, block: blockID)
        // A fold or unfold rebuilt the layout: take over the pane's live host instead of starting over.
        if let pool, let host = pool.host(for: key) {
            let c = Container(host, key: key, pool: pool)
            pool.attach(c)
            apply(host)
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
        host.echoContext = { [weak server, blockID] in
            let meta = server?.meta[blockID]
            return (agent: meta?.agentKind != nil, foreground: meta?.foreground)
        }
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
        if block?.isShell == false {
            host.blockActions = PaneBlockActions(server: server, sessionID: sessionID, blockID: blockID) { [weak appWindow, id = server.id, sessionID, blockID] a in
                appWindow?.palette.runServer(id, name: a.name, args: nil, title: a.title,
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
        host.onUse = { [weak model] in model?.awake.acted() }
        host.onInView = { [weak model, id = server.id, blockID] on in
            model?.awake.pane(.init(server: id, block: blockID), inView: on)
        }
        if let center = appWindow?.palette {
            host.onServerRun = { [weak center, weak server, blockID] name, title in
                guard let center, let server else { return nil }
                return center.keyRun(server, block: blockID, action: name, title: title)
            }
            host.beforeServerRun = { [weak center, weak server] in
                if let center, let server { await center.clearTheWay(server) }
            }
        }
        apply(host)
        let c = Container(host, key: key, pool: pool)
        if let pool {
            pool.add(host, for: key)
            pool.attach(c)
        } else {
            c.adopt()
        }
        return c
    }

    func updateUIView(_ c: Container, context: Context) {
        // A newer PaneView shows this host now; this one is on its way out.
        guard c.owns else { return }
        apply(c.host)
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
        host.onCommand = commandHandler
        // Under the palette no pane is the front pane (`PaneFront`). Set before `isActive`
        // and told after it, so a palette that closes onto another pane is one change.
        host.underPalette = appWindow?.goTo != nil
        host.underCover = tabCovered || appWindow?.coverShown == true
        // Before `isActive` too, so a pane under the setup guide never asks for the keyboard.
        host.setUnderGuide(appWindow?.guide != nil)
        host.isActive = active
        host.refreshProgramFocus()
        host.onFocus = onFocus
        host.onSwipe = onSwipe
        host.handleStrips = handleStrips
        // After a reconnect the server is asked again whether it takes files.
        if server.phase == .online { host.refreshFiles() }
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

        init(_ host: TerminalHost, key: TerminalHostPool.Key, pool: TerminalHostPool?) {
            self.host = host
            self.key = key
            self.pool = pool
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError() }

        /// This container shows the host now.
        var owns: Bool { host.superview === self }

        func adopt() {
            guard !owns else { return }
            // UIKit takes the keyboard from a view it moves; the host takes it back where it lands.
            host.noteKeyboardBeforeMove()
            host.frame = bounds
            addSubview(host)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { pool?.show(key) }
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
/// closes (`keep`). Owned by `RootView`.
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
    /// Each pane's compose, open or not, and its draft, whether or not the pane has a host
    /// (`ComposeIntake`'s).
    @ObservationIgnored let composeSlots: ComposeSlots
    @ObservationIgnored private var containers: [Key: [Weak]] = [:]
    /// The parked panes, oldest first.
    @ObservationIgnored private(set) var parked: [Key] = []
    /// The warm panes, oldest first: off screen with their streams running (`WarmPolicy`).
    @ObservationIgnored private(set) var warm: [Key] = []
    /// The network is cellular or a hotspot. `RootView` says; tests put their own here.
    @ObservationIgnored var expensiveNetwork: () -> Bool = { false }
    /// Low Power Mode and the thermal state. Tests put their own here.
    @ObservationIgnored var power: () -> (lowPower: Bool, hot: Bool) = {
        let p = ProcessInfo.processInfo
        return (p.isLowPowerModeEnabled, p.thermalState == .serious || p.thermalState == .critical)
    }
    /// How many panes may be warm right now.
    private var warmLimit: Int {
        let p = power()
        return WarmPolicy.limit(WarmPolicy.Facts(foreground: backgroundedAt == nil, lowPower: p.lowPower, hot: p.hot,
                                                 expensive: expensiveNetwork()))
    }
    /// The computers of the app, as `keep` last heard them. Nil: not told yet.
    @ObservationIgnored private var servers: Set<UUID>?
    @ObservationIgnored var limits = ParkLimits()
    /// The clock the time in the background is read from. Tests put their own here.
    @ObservationIgnored var now: () -> CFTimeInterval = { CACurrentMediaTime() }
    @ObservationIgnored private var backgroundedAt: CFTimeInterval?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(composeSlots: ComposeSlots = ComposeSlots()) {
        self.composeSlots = composeSlots
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ body: @escaping @MainActor (TerminalHostPool) -> Void) {
            // Never removed: the pool lives as long as the app's root, and the closure holds it weakly.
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
        for key in parked + warm where stale(key) { hosts[key]?.evict() }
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
    /// panes keeps its host, screen, history, place in the parked and warm lists and compose
    /// draft under the new session's key, so the tab shows in its new session with the same
    /// terminals, and its stream opens again through the new session once
    /// (`TerminalHost.moved(to:)`).
    func moved(server: UUID, blocks: [String], from: String, to: String) {
        for b in blocks {
            let old = Key(server: server, session: from, block: b), new = Key(server: server, session: to, block: b)
            composeSlots.rekey(old, to: new)
            if let o = owed, o.key == old { owed = (new, o.quiet, o.until) }
            guard let host = hosts.removeValue(forKey: old) else { continue }
            // A host the new key already has (none, unless a view of the destination showed the
            // pane before this) gives way to the one with the screen.
            if let other = hosts[new], other !== host { other.evict() }
            let boxes = containers.removeValue(forKey: old) ?? []
            for w in boxes { w.c?.key = new }
            containers[new, default: []].append(contentsOf: boxes)
            parked = parked.map { $0 == old ? new : $0 }
            warm = warm.map { $0 == old ? new : $0 }
            // Its callbacks name its key: added again under the new one, which also hands the
            // vertical bar's Hide Keyboard to the new key.
            hideKeyboard.set(old, shown: false)
            add(host, for: new)
            host.moved(to: to)
        }
    }

    /// A pane has been off screen for its settle time: it stays warm if the limit allows one
    /// more, and the warm panes over the limit park, oldest first.
    private func didLeave(_ key: Key) {
        guard let host = hosts[key] else { return }
        // Its computer was removed while it was on screen: there is nothing to come back to.
        if let servers, !servers.contains(key.server) { return host.evict() }
        guard warmLimit > 0 else { return host.park() }
        warm.removeAll { $0 == key }
        warm.append(key)
        host.warm()
        settleWarm()
        trim()
    }

    /// Parks the warm panes over the limit, which may have fallen to none (the background, Low
    /// Power Mode, a hot phone) or to one (a cellular network). Also called when a network
    /// change may have lowered it.
    func settleWarm() {
        let limit = warmLimit
        while warm.count > limit, let oldest = warm.first {
            hosts[oldest]?.park()
            // `park` takes it off the list (`didPark`); a pane that is gone is taken off here.
            if warm.first == oldest { warm.removeFirst() }
        }
    }

    /// What the app shows changed: parked panes of a server the user left, of a server that is
    /// gone, and of a session that closed are let go (`ParkPolicy.isStale`).
    func keep(selected: UUID?, servers: Set<UUID>, sessions: [UUID: Set<String>]) {
        self.servers = servers
        evictParked { key in
            ParkPolicy.isStale(server: key.server, session: key.session, selected: selected, servers: servers, sessions: sessions)
        }
    }

    private func didPark(_ key: Key) {
        warm.removeAll { $0 == key }
        parked.removeAll { $0 == key }
        parked.append(key)
        trim()
    }

    /// Keeps the panes off screen within `limits`, parked and warm together: the parked ones
    /// are the older.
    private func trim() {
        let sized = (parked + warm).map { (key: $0, bytes: hosts[$0]?.keptBytes ?? 0) }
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

    /// The vertical bar's Hide Keyboard item: the pane whose key bar it hides now. Only the tab's
    /// toolbar reads it, where the system has a vertical bar.
    let hideKeyboard = HideKeyboardItem()

    /// The agent board covers every pane (`TerminalHost.setCovered`), the ones made later too.
    @ObservationIgnored private(set) var covered = false
    /// A hardware key reached a pane. The hosts are told only while someone listens.
    @ObservationIgnored var onKeyPress: (() -> Void)? {
        didSet { for host in hosts.values { host.onKeyPress = onKeyPress } }
    }

    /// `softwareKeyboard`: the software keyboard is on screen as the cover comes.
    func setCovered(_ c: Bool, softwareKeyboard: Bool = false) {
        guard c != covered else { return }
        covered = c
        for host in hosts.values { host.setCovered(c, softwareKeyboard: softwareKeyboard) }
    }

    /// The app is locked (`TerminalHost.setLocked`), and its cover hides the key bars, which
    /// live in the keyboard's window with Compose's text (`LockCover`). The panes made later too.
    @ObservationIgnored private var locked = false
    @ObservationIgnored private var keyBarsHidden = false

    func setLocked(_ on: Bool) {
        locked = on
        for host in hosts.values { host.setLocked(on) }
    }

    /// Hidden by opacity: a bar that is `isHidden` gives up its room, and the panes would move.
    func setKeyBarsHidden(_ on: Bool) {
        keyBarsHidden = on
        for host in hosts.values { host.keyBar.alpha = on ? 0 : 1 }
    }

    /// The sidebar's drawer came over the panes with the software keyboard up, or went
    /// (`TerminalHost.setUnderDrawer`).
    func setUnderDrawer(_ up: Bool, restore: Bool = true) {
        for host in hosts.values { host.setUnderDrawer(up, restore: restore) }
    }

    /// A keyboard the palette owes the pane it showed (`owe`): shown or quiet, until it expires.
    @ObservationIgnored private var owed: (key: Key, quiet: Bool, until: CFTimeInterval)?
    @ObservationIgnored private var owedExpiry: DispatchWorkItem?
    /// Told once when an owed keyboard was taken or ran out.
    @ObservationIgnored var onOwedSettled: (() -> Void)?
    static let owedLifetime: CFTimeInterval = 2

    /// The palette showed another pane while the keyboard was up: that pane's host takes it once
    /// it is active and on screen, also a host that is still to be made (another session or
    /// server). It runs out after `owedLifetime`, so a later pane switch never raises it unasked.
    func owe(_ key: Key, quiet: Bool) {
        owedExpiry?.cancel()
        owed = (key, quiet, CACurrentMediaTime() + Self.owedLifetime)
        let work = DispatchWorkItem { [weak self] in self?.settleOwed() }
        owedExpiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.owedLifetime, execute: work)
    }

    /// Whether `key`'s host, which asked at `asked`, takes a keyboard, and quietly or not; at
    /// most once. In time is by when it asked: a stall before its turn must not cost it.
    func takeOwed(_ key: Key, asked: CFTimeInterval = CACurrentMediaTime()) -> Bool? {
        guard let o = owed, o.key == key, asked < o.until else { return nil }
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

    func add(_ host: TerminalHost, for key: Key) {
        hosts[key] = host
        hostsChanged &+= 1
        if covered { host.setCovered(true) }
        host.setLocked(locked)
        host.keyBar.alpha = keyBarsHidden ? 0 : 1
        host.onKeyPress = onKeyPress
        host.takeOwedKeyboard = { [weak self] asked in self?.takeOwed(key, asked: asked) }
        // A pane on its way out (its tab was left) loses the focus as the next one gains it.
        host.onCameToFront = { [weak self, weak host] in
            guard let self, let host else { return }
            for other in self.hosts.values where other !== host { other.leftForAnother() }
        }
        host.anotherIsFront = { [weak self, weak host] in
            guard let self, let host else { return false }
            return self.hosts.values.contains { $0 !== host && $0.isFrontPane }
        }
        host.onBarHidesKeyboard = { [weak self] shown in self?.hideKeyboard.set(key, shown: shown) }
        if host.barHidesKeyboard { hideKeyboard.set(key, shown: true) }
        host.canPark = true
        host.onParked = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host else { return }
            self.didPark(key)
        }
        host.onLeft = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host else { host?.park(); return }
            self.didLeave(key)
        }
        host.onUnparked = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host else { return }
            self.parked.removeAll { $0 == key }
            self.warm.removeAll { $0 == key }
        }
        host.onStopped = { [weak self, weak host] in
            guard let self, let host, self.hosts[key] === host else { return }
            self.hosts[key] = nil
            self.hostsChanged &+= 1
            self.containers[key] = nil
            self.hideKeyboard.set(key, shown: false)
            self.parked.removeAll { $0 == key }
            self.warm.removeAll { $0 == key }
        }
    }

    @ObservationIgnored private var showing: Set<Key> = []
    @ObservationIgnored private var showAgain: Set<Key> = []

    /// A new container for the pane.
    func attach(_ c: PaneHostView.Container) {
        containers[c.key, default: []].removeAll { $0.c == nil || $0.c === c }
        containers[c.key, default: []].append(Weak(c))
        show(c.key)
    }

    /// A container went away. If it showed the host, the host goes back to one that is left.
    func detach(_ c: PaneHostView.Container) {
        containers[c.key]?.removeAll { $0.c == nil || $0.c === c }
        guard c.owns else { return }
        if Self.target(live(c.key)) != nil {
            show(c.key)
        } else {
            c.host.scheduleStop()
        }
    }

    private func live(_ key: Key) -> [PaneHostView.Container] { containers[key]?.compactMap(\.c) ?? [] }

    /// The container that shows the host: the newest one in a window, else the newest. SwiftUI
    /// builds containers it never puts on screen (to measure a transition, or for a layout it then
    /// drops) and doesn't always tear them down; one of those must not take the host from the
    /// container on screen, or the pane goes blank and loses the keyboard.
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
            Self.target(live(key))?.adopt()
        } while showAgain.contains(key)
    }
}

/// Tells the pool when parked panes have nowhere to come back to: the user left their server,
/// the server is gone, or their session closed. A view of no size that reads only the selection's
/// server and the session lists, so nothing else re-renders for it.
struct ParkWatcher: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var appWindow
    let pool: TerminalHostPool

    private struct Facts: Equatable {
        var selected: UUID?
        var servers: Set<UUID>
        /// The sessions of each server that is online.
        var sessions: [UUID: Set<String>]
        /// The servers whose sessions and tabs were read on this connection: a session missing
        /// there is gone, and its drafts go (`ComposeIntake.prune`).
        var synced: Set<UUID>
    }

    var body: some View {
        let facts = Facts(selected: appWindow.selection?.serverID, servers: Set(model.servers.map(\.id)),
                          sessions: Dictionary(model.servers.filter { $0.phase == .online }.map { ($0.id, Set($0.sessions.map(\.id))) },
                                               uniquingKeysWith: { a, _ in a }),
                          synced: Set(model.servers.filter(\.synced).map(\.id)))
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: facts) { _, now in
                pool.keep(selected: now.selected, servers: now.servers, sessions: now.sessions)
                model.compose.prune()
                model.messages.tidy()
            }
            // On a cellular network or a hotspot one pane less stays warm.
            .onChange(of: model.network?.snapshot.expensive ?? false, initial: true) { _, expensive in
                pool.expensiveNetwork = { expensive }
                pool.settleWarm()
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
