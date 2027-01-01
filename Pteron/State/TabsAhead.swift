import GameController
import RexKit
import UIKit

/// Which panes of the open session are loaded before they are opened, and which go again (docs/terminal.md, Panes ahead).
/// The rules alone: `TabsAhead` asks and acts.
enum AheadPolicy {
    enum Limits {
        /// Loads at the same time. On a slow link each one makes the next key and the next visit wait for what is under
        /// way, and a load that is cut is lost whole.
        static let atOnce = 6, atOnceSlow = 2
        /// How often the load of a pane may fail or be cut in an hour.
        static let tries = 2
        /// The person did nothing for this long, and on a slow link the tab they went to has been current for it.
        static let rest: TimeInterval = 1
        /// On a slow link, after typing cut a load: no key for so long, longer each time.
        static let cooldowns: [TimeInterval] = [10, 30, 60]
        /// All loads together bring less than this a second: the link is too slow for any.
        static let least = 15 * 1024
        static let judged: TimeInterval = 10
        /// What all panes off screen may bring in `spell` on a paid network, as it is once unpacked: nobody tells the app
        /// how well a connection compresses. A cut load costs what was under way too.
        static let paid = 10 << 20, spell: TimeInterval = 3600, cut = 64 << 10
        /// On a paid network a pane that writes more than this is busy, and one busy pane may go on.
        static let busy = 1024, busyWindow: CFTimeInterval = 30
        /// A snapshot this long is a large one. They are held whole beside the terminal they become.
        static let large = 4 << 20, largeAtOnce = 2
        /// Room kept for a pane whose size isn't known: a history of 10,000 rows takes 6 to 10 MB.
        static let reserve = 8 << 20
        /// No load for so long after the system wanted memory back.
        static let strained: TimeInterval = 600
    }

    struct Facts: Equatable {
        /// The computer is connected and its Rex sends snapshots; the sample computer never is.
        var connected = true
        /// In the foreground, and not locked.
        var inFront = true
        var lowPower = false
        var hot = false
        /// Low Data Mode.
        var lowData = false
        /// Cellular or a hotspot.
        var paid = false
        /// What is paid for is used up.
        var spent = false
        /// Not known to be fast.
        var slow = false
        /// The loads brought too little here (`Limits.least`).
        var tooSlow = false
        /// The system wanted memory back.
        var strained = false
        /// Every pane on screen is current, there is one, and nothing typed is on its way.
        var shownIsReady = true
        /// The keyboard or Compose is up.
        var writes = false
        /// Another pane off screen, one that was open, is busy.
        var othersBusy = false
        var now: TimeInterval = 0
        var usedAt = -TimeInterval.infinity
        /// When the tab the person went to became current.
        var settledAt = -TimeInterval.infinity
        /// The end of the wait after typing cut a load.
        var quietUntil = -TimeInterval.infinity
        /// Places and memory left for panes off screen, without what the loads under way will take.
        var places = 12
        var bytes = 96 << 20
    }

    enum State: Equatable {
        case absent
        case loading
        case live
        /// Set aside. `goesOn`: its computer still has the stream.
        case parked(goesOn: Bool)
        /// It is or was on screen: no business of this.
        case opened
    }

    struct Pane<Key: Hashable> {
        var key: Key
        var state = State.absent
        var tries = 0
        var busy = false
        /// Its snapshot and its terminal as they were last time, or the snapshot as far as it has come.
        var snapshot: Int?
        var memory: Int?
    }

    struct Plan<Key: Hashable>: Equatable {
        var load: [Key] = []
        /// Go on with the stream of one that was set aside.
        var resume: [Key] = []
        /// End the load of these, which are lost with it, or let go of what can't go on.
        var drop: [Key] = []
        /// Set aside, with their screens.
        var park: [Key] = []
        /// Ask again after this long.
        var again: TimeInterval?
    }

    /// `panes`: those of the open session, one for each tab, the likeliest to be opened first.
    static func plan<Key: Hashable>(_ f: Facts, _ panes: [Pane<Key>]) -> Plan<Key> {
        var plan = Plan<Key>()
        let loading = panes.filter { $0.state == .loading }, live = panes.filter { $0.state == .live }
        guard f.connected, f.inFront, !f.lowPower, !f.hot, !f.lowData, !(f.paid && f.spent) else {
            plan.drop = loading.map(\.key)
            plan.park = live.map(\.key)
            return plan
        }
        if f.paid { plan.park = live.filter(\.busy).dropFirst(f.othersBusy ? 0 : 1).map(\.key) }
        let yields = f.slow && (f.writes || !f.shownIsReady)
        if yields || f.tooSlow || f.strained {
            plan.drop = loading.map(\.key)
            return plan
        }
        guard f.shownIsReady else { return plan }

        var free = (f.slow ? Limits.atOnceSlow : Limits.atOnce) - loading.count
        var places = f.places, bytes = f.bytes
        var large = loading.count { ($0.snapshot ?? 0) > Limits.large }
        // A small one is whole before anything needs the link, and a cut one brought nothing.
        let small = { (p: Pane<Key>) in f.slow && p.snapshot.map { $0 <= Limits.cut } ?? false }
        for p in panes.filter(small) + panes.filter({ !small($0) }) where free > 0 && !(f.paid && p.busy) {
            let isLarge = (p.snapshot ?? 0) > Limits.large
            switch p.state {
            case .parked(goesOn: true):
                plan.resume.append(p.key)
            case .absent, .parked(goesOn: false):
                guard p.tries < Limits.tries, !(isLarge && large >= Limits.largeAtOnce) else { continue }
                let isNew = p.state == .absent
                if isNew {
                    let needs = max(p.memory ?? Limits.reserve, p.snapshot ?? 0)
                    guard places > 0, bytes >= needs else { continue }
                    places -= 1
                    bytes -= needs
                } else {
                    plan.drop.append(p.key)
                }
                if isLarge { large += 1 }
                plan.load.append(p.key)
            case .loading, .live, .opened: continue
            }
            free -= 1
        }
        guard !plan.load.isEmpty || !plan.resume.isEmpty else {
            if !loading.isEmpty { plan.again = Limits.judged }
            return plan
        }
        var start = f.usedAt + Limits.rest
        if f.slow { start = max(start, f.settledAt + Limits.rest, f.quietUntil) }
        if f.now < start {
            (plan.load, plan.resume, plan.drop) = ([], [], [])
            plan.again = start - f.now
        } else {
            plan.again = Limits.judged
        }
        return plan
    }

    /// `tabs` in the order in which they are likely to be opened: where Next Agent goes, the ones viewed last, the
    /// neighbours of the one on screen in the strip, the rest.
    static func order<Tab: Hashable>(_ tabs: [Tab], shown: Tab?, agents: [Tab], recent: [Tab]) -> [Tab] {
        let at = shown.flatMap { tabs.firstIndex(of: $0) }
        let near = tabs.indices.sorted { a, b in
            guard let at, abs(a - at) != abs(b - at) else { return a < b }
            return abs(a - at) < abs(b - at)
        }.map { tabs[$0] }
        var left = Set(tabs)
        if let shown { left.remove(shown) }
        return (agents + recent + near).filter { left.remove($0) != nil }
    }
}

/// What came in the last hour, to the minute.
struct SlidingMeter {
    private var minutes: [(at: Int, count: Int)] = []

    mutating func add(_ count: Int, at now: TimeInterval) {
        let minute = Int(now / 60)
        if minutes.last?.at == minute { minutes[minutes.count - 1].count += count } else { minutes.append((minute, count)) }
        if minutes.count > 62 { minutes.removeFirst() }
    }

    /// A minute that is partly older counts whole.
    func total(at now: TimeInterval) -> Int {
        let first = Int((now - AheadPolicy.Limits.spell) / 60)
        return minutes.reduce(0) { $1.at >= first ? $0 + $1.count : $0 }
    }
}

/// Loads the tabs of the open session before they are opened (`AheadPolicy`), through the pool.
@MainActor
final class TabsAhead {
    typealias Key = TerminalHostPool.Key

    private unowned let model: AppModel
    private var pool: TerminalHostPool { model.pool }
    private let limits = AheadPolicy.Limits.self
    /// Tests put their own here.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var hardwareKeyboard: () -> Bool = { GCKeyboard.coalesced != nil }

    /// The loads under way, and what each brought.
    private var loads: [Key: Int] = [:]
    /// When loads of a pane failed or were cut.
    private var failed: [Key: [TimeInterval]] = [:]
    /// What a pane took last time.
    private var sizes: [Key: (snapshot: Int, memory: Int?)] = [:]
    private var rates: [Key: WarmRate] = [:]
    private var busy: Set<Key> = []
    private var paid = SlidingMeter()

    /// The connection all of these are about: another one begins anew.
    private var connection: (server: UUID, serial: Int)?
    private var cuts = 0
    private var typedAt = -TimeInterval.infinity
    private var tooSlow = false
    /// Since when loads are judged, what had come by then, and which were under way.
    private var judged: (at: TimeInterval, loads: Set<Key>)?
    private var brought = 0

    private var usedAt = -TimeInterval.infinity
    private var settledAt = -TimeInterval.infinity
    /// The person went to a tab that isn't current yet.
    private var goes = false
    private var hasShown = false
    private var strainedUntil = -TimeInterval.infinity
    private var looks = false
    /// The next look by itself, and when.
    private var timer: (work: DispatchWorkItem, at: TimeInterval)?
    private var observers: [NSObjectProtocol] = []

    init(model: AppModel) {
        self.model = model
        pool.onNews = { [weak self] in self?.lookSoon() }
        pool.onShows = { [weak self] in self?.shows($0) }
        pool.onPressure = { [weak self] in
            guard let self else { return }
            self.strainedUntil = self.now() + self.limits.strained
        }
        pool.onUnseenBytes = { [weak self] in self?.came($1, for: $0, output: $2) }
        // Never removed: this lives as long as the app.
        let hears: [(Notification.Name, @MainActor (TabsAhead) -> Void)] = [
            (UIResponder.keyboardWillShowNotification, { $0.keyboardComes() }),
            (UIResponder.keyboardDidHideNotification, { $0.lookSoon() }),
        ]
        observers = hears.map { name, body in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { body(self) } }
            }
        }
    }

    // MARK: What the person does

    /// A touch or a key. What it changed is looked at once nothing has been done for a while, never in its own turn.
    func touched() {
        usedAt = now()
        look(after: limits.rest)
    }

    /// A key, a paste or a message: on a slow link it would wait behind whatever loads.
    func typed(on computer: ServerConnection) {
        guard computer === server else { return }
        touched()
        typedAt = usedAt
        cutForTyping()
    }

    private func keyboardComes() {
        guard writes else { return lookSoon() }
        typedAt = now()
        cutForTyping()
    }

    private func cutForTyping() {
        guard let server, server.control.linkIsSlow, !loads.isEmpty else { return }
        cutAll()
        cuts += 1
    }

    /// A pane comes on screen. If it loads it goes on, and on a slow link nothing else does.
    private func shows(_ key: Key) {
        loads[key] = nil
        goes = hasShown
        hasShown = true
        if let server, server.control.linkIsSlow { cutAll() }
        lookSoon()
    }

    private func cutAll() {
        for key in loads.keys { drop(key) }
    }

    /// The load of a pane ends, and with it all that came.
    private func drop(_ key: Key) {
        if loads[key] != nil {
            loads[key] = nil
            fails(key)
            if pool.expensiveNetwork() { spend(limits.cut) }
        }
        pool.dropAhead(key)
    }

    private func fails(_ key: Key) { failed[key, default: []].append(now()) }

    // MARK: What comes

    private func came(_ count: Int, for key: Key, output: Bool) {
        if pool.expensiveNetwork() {
            spend(count)
            if output {
                var rate = rates[key] ?? {
                    var fresh = WarmRate(limit: limits.busy, window: limits.busyWindow)
                    fresh.reset(at: now())
                    return fresh
                }()
                if rate.add(count, at: now()), busy.insert(key).inserted { lookSoon() }
                rates[key] = rate
            }
        }
        guard !output, let had = loads[key] else { return }
        brought += count
        loads[key] = had + count
        let large = loads.values.count { $0 > limits.large }
        // Nobody could know its size before. The next one begins when another is whole.
        guard had <= limits.large, had + count > limits.large, large > limits.largeAtOnce else { return }
        sizes[key] = (had + count, sizes[key]?.memory)
        // Not inside the stream's own work.
        DispatchQueue.main.async { [weak self] in
            self?.drop(key)
            self?.look()
        }
    }

    private func spend(_ count: Int) {
        paid.add(count, at: now())
        if !pool.unseenSpent, paid.total(at: now()) >= limits.paid {
            pool.unseenSpent = true
            DispatchQueue.main.async { [weak self] in self?.look() }
        }
    }

    // MARK: Looking

    /// The server of the tab on screen.
    private var server: ServerConnection? { model.front.selection.flatMap { model.server($0.serverID) } }

    /// The panes on screen that take part: one of a computer that is away says nothing of the link.
    private var shown: [TerminalHost] { pool.shown.filter { !$0.paneClosed && $0.stream.control.state == .connected } }

    private var writes: Bool {
        shown.contains { $0.composeSlot.open || $0.hasKeyboard && !hardwareKeyboard() }
    }

    func lookSoon() {
        guard !looks else { return }
        looks = true
        DispatchQueue.main.async { [weak self] in
            self?.looks = false
            self?.look()
        }
    }

    /// The active pane of each tab of the open session. What the watcher in the root follows (`ParkWatcher`): it reads no
    /// title and no status, which change all the time.
    func tabs() -> [String: String] {
        guard let sel = model.front.selection, let view = model.server(sel.serverID)?.views[sel.sessionID] else { return [:] }
        return Dictionary(view.windows.compactMap { w in ActivePane.of(w, phone: model.focusedPane[w.id]).map { (w.id, $0) } },
                          uniquingKeysWith: { a, _ in a })
    }

    /// Those of them that may be loaded, the likeliest to be opened first.
    private func panes() -> [Key] {
        guard let sel = model.front.selection, let server = model.server(sel.serverID), let view = server.views[sel.sessionID] else { return [] }
        let active = tabs()
        let agents = NextAgent.stops(model.front).filter { $0.server.id == server.id && $0.key.sessionID == sel.sessionID }.map(\.key.windowID)
        let recent = model.recentTabs.filter { $0.serverID == server.id && $0.sessionID == sel.sessionID }.map(\.windowID)
        return AheadPolicy.order(view.windows.map(\.id), shown: sel.windowID, agents: agents, recent: recent).compactMap { id in
            guard let pane = active[id], let block = view.window(id)?.block(pane),
                  server.drawsAsTerminal(block), !server.transferring.contains(pane), server.currentMeta(pane)?.exited != true else { return nil }
            return Key(server: server.id, session: sel.sessionID, block: pane)
        }
    }

    private func facts(_ server: ServerConnection) -> AheadPolicy.Facts {
        let time = now(), power = pool.power(), room = pool.room
        var f = AheadPolicy.Facts()
        f.connected = server.control.state == .connected && !server.isSample && server.control.serverRevision >= RexAPI.snapshotAtHello
        f.inFront = pool.inFront && !model.lock.hides
        (f.lowPower, f.hot) = power
        f.lowData = model.network?.snapshot.constrained ?? false
        f.paid = pool.expensiveNetwork()
        f.spent = paid.total(at: time) >= limits.paid
        f.slow = server.control.linkIsSlow
        f.tooSlow = tooSlow
        f.strained = time < strainedUntil
        let shown = self.shown
        f.shownIsReady = !shown.isEmpty && shown.allSatisfy { $0.hasScreen && $0.stream.isCurrent } && !server.control.inputActivity.busy
        f.writes = writes
        f.othersBusy = pool.warm.contains(where: busy.contains)
        (f.now, f.usedAt, f.settledAt) = (time, usedAt, settledAt)
        if cuts > 0 { f.quietUntil = typedAt + limits.cooldowns[min(cuts, limits.cooldowns.count) - 1] }
        f.places = room.panes
        f.bytes = room.bytes - loads.reduce(0) { $0 + max(limits.reserve, $1.value) }
        return f
    }

    private func state(_ key: Key) -> AheadPolicy.State {
        guard let host = pool.hostToShow(for: key) else { return .absent }
        // One that writes too much stays as it is until somebody opens it.
        if !host.isAhead || host.writesTooMuch { return .opened }
        if host.isParked { return .parked(goesOn: host.stream.canGoOn) }
        return loads[key] == nil ? .live : .loading
    }

    private func plan(_ facts: AheadPolicy.Facts, _ keys: [Key]) -> AheadPolicy.Plan<Key> {
        let since = now() - limits.spell
        return AheadPolicy.plan(facts, keys.map { key in
            AheadPolicy.Pane(key: key, state: state(key), tries: failed[key]?.count { $0 > since } ?? 0, busy: busy.contains(key),
                             snapshot: loads[key] ?? sizes[key]?.snapshot, memory: sizes[key]?.memory)
        })
    }

    func look() {
        timer?.work.cancel()
        timer = nil
        let server = self.server
        if let server, connection?.server != server.id || connection?.serial != server.connectionSerial {
            connection = (server.id, server.connectionSerial)
            (cuts, tooSlow, judged) = (0, false, nil)
        }
        if !pool.expensiveNetwork() { (rates, busy) = ([:], []) }
        let spent = pool.expensiveNetwork() && paid.total(at: now()) >= limits.paid
        if pool.unseenSpent != spent {
            pool.unseenSpent = spent
            pool.settleWarm()
        }
        settleLoads()
        if goes, shown.contains(where: { $0.stream.isCurrent }), shown.allSatisfy({ $0.stream.isCurrent }) {
            goes = false
            settledAt = now()
        }
        let keys = panes()
        pool.aheadOrder = keys
        // A tab that closed or moved, another session, another computer.
        for key in pool.ahead where !keys.contains(key) {
            loads[key] = nil
            pool.dropAhead(key)
        }
        guard let server else { return }
        judge()
        let plan = self.plan(facts(server), keys)
        for key in plan.drop { drop(key) }
        for key in plan.park { pool.hostToShow(for: key)?.parkAhead() }
        for key in plan.resume { pool.hostToShow(for: key)?.resumeAhead() }
        for key in plan.load { load(key, on: server) }
        // What was typed is answered, and the hour goes by, with no news of it.
        let isUsed = now() - usedAt < limits.rest || server.control.inputActivity.busy
        if let again = plan.again ?? (isUsed ? limits.rest : spent ? 60 : nil) { look(after: again) }
    }

    /// Looks in `wait` at the latest.
    private func look(after wait: TimeInterval) {
        let at = now() + wait
        if let timer, timer.at <= at { return }
        timer?.work.cancel()
        let work = DispatchWorkItem { [weak self] in self?.look() }
        timer = (work, at)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// The loads that are over: whole, or lost with their socket.
    private func settleLoads() {
        for (key, bytes) in loads {
            guard let host = pool.hostToShow(for: key) else {
                loads[key] = nil
                fails(key)
                continue
            }
            if host.hasScreen {
                loads[key] = nil
                sizes[key] = (bytes, host.keptBytes)
            } else if host.isParked {
                drop(key)
            }
        }
    }

    /// Only a load that ran all the time tells: small ones are over before the link has shown anything.
    private func judge() {
        guard !loads.isEmpty else { return judged = nil }
        guard let since = judged, !since.loads.isDisjoint(with: loads.keys) else { return startJudging() }
        let time = now() - since.at
        guard time >= limits.judged else { return }
        tooSlow = Double(brought) < Double(limits.least) * time
        startJudging()
    }

    private func startJudging() {
        judged = (now(), Set(loads.keys))
        brought = 0
    }

    private func load(_ key: Key, on server: ServerConnection) {
        pool.openAhead(key) {
            HostFactory(server: server, sessionID: key.session, blockID: key.block, model: model, pool: pool, prefs: model.prefs,
                        theme: model.prefs.theme, appWindow: nil).make(ahead: true)
        }
        loads[key] = 0
        if judged == nil { startJudging() }
    }

    // MARK: Who waits for it

    /// On a slow link the computer's own reads wait while this is true: the open session's tabs load, or will in a moment.
    func wantsLink(of server: ServerConnection) -> Bool {
        guard server === self.server, server.control.linkIsSlow else { return false }
        if !loads.isEmpty { return true }
        var ready = facts(server)
        guard !ready.writes else { return false }
        // The pong is still out, or the second is running.
        let soon = max(usedAt, settledAt) + limits.rest
        (ready.shownIsReady, ready.now) = (true, max(ready.now, min(soon, ready.now + limits.rest)))
        return !plan(ready, panes()).load.isEmpty
    }
}
