import RexKit
import UIKit

/// Which panes of the open session are loaded before they are opened, and which go again (docs/terminal.md, Panes ahead).
/// The rules alone: `TabsAhead` asks and acts.
enum AheadPolicy {
    enum Limits {
        /// Loads at the same time on a link measured fast. On any other, on a paid network and over SSH, where one connection
        /// carries everything, it is one: the next key and the next visit wait for what is under way, and a load that is
        /// cut is lost whole.
        static let atOnce = 6
        /// Over SSH a pane that is opened needs a channel too.
        static let liveOverSSH = 4
        /// How often a pane's stream may end by itself in an hour.
        static let tries = 2
        /// The person did nothing for this long, and on a slow link the tab they went to has been current for it.
        static let rest: TimeInterval = 1
        /// No key, paste or message for so long where typing ends a load.
        static let typing: TimeInterval = 3
        /// The same after typing, or the pane on screen that fell behind, cut a load: longer each time.
        static let cooldowns: [TimeInterval] = [10, 30, 60]
        /// A load that brings less than this a second over `judged`, from its first byte on: the link is too slow for any.
        static let least = 15 * 1024
        static let judged: TimeInterval = 10
        /// A load that brought nothing for so long ends.
        static let silent: TimeInterval = 20
        /// What the panes ahead may bring in `spell` on a paid network, as it is once unpacked: nobody tells the app
        /// how well a connection compresses. A cut load costs what was under way too.
        static let paid = 10 << 20, spell: TimeInterval = 3600, cut = 64 << 10
        /// What their programs may write together in `outputSpell` on a slow link or a paid network.
        static let output = 30 << 10, outputSpell: TimeInterval = 30
        /// A snapshot this long is a large one. They are held whole beside the terminal they become.
        static let large = 4 << 20, largeAtOnce = 2
        /// Room kept for a pane whose size isn't known: a history of 10,000 rows takes 6 to 10 MB.
        static let reserve = 8 << 20
        /// No load for so long after the system wanted memory back.
        static let strained: TimeInterval = 600
    }

    struct Facts: Equatable {
        /// The computer is connected and has answered since the app came back, and its Rex sends snapshots; the sample
        /// computer never is.
        var connected = true
        /// In the foreground, and not locked.
        var inFront = true
        var lowPower = false
        var hot = false
        /// Low Data Mode.
        var lowData = false
        /// Cellular or a hotspot, and whether what is paid for is used up.
        var paid = false, spent = false
        /// Not known to be fast.
        var slow = false
        var ssh = false
        /// What loads stands in front of the next key and the next tab.
        var oneLine: Bool { slow || ssh }
        /// The last load brought too little here (`Limits.least`).
        var tooSlow = false
        /// The system wanted memory back.
        var strained = false
        /// A pane is on screen, each of them is current, and nothing typed is on its way.
        var ready = true
        /// A pane on screen isn't current.
        var behind = false
        var now: TimeInterval = 0
        var usedAt = -TimeInterval.infinity
        /// When the tab the person went to became current.
        var settledAt = -TimeInterval.infinity
        /// The end of the wait after typing, or after the pane on screen fell behind.
        var quietUntil = -TimeInterval.infinity
        /// Places and memory left for panes off screen, without what the loads under way will take.
        var places = 12
        var bytes = 96 << 20
    }

    enum State: Equatable {
        case absent
        case loading
        case live
        /// Set aside until it is opened.
        case parked
        /// The same, and its computer has let go of its stream.
        case stale
        /// It is or was on screen, or somebody is on the way to it: no business of this.
        case opened
    }

    struct Pane<Key: Hashable> {
        var key: Key
        var state = State.absent
        var tries = 0
        /// Its snapshot and its terminal as they were last time, or the snapshot as far as it has come.
        var snapshot: Int?
        var memory: Int?
    }

    struct Plan<Key: Hashable>: Equatable {
        var load: [Key] = []
        /// End the load of these, which are lost with it, or let go of what can't go on.
        var drop: [Key] = []
        /// Set aside, with their screens.
        var park: [Key] = []
        /// There is something to load, now or later.
        var waits = false
        /// It may begin after this long.
        var again: TimeInterval?
    }

    /// `panes`: those of the open session, one for each tab, the likeliest to be opened first.
    static func plan<Key: Hashable>(_ f: Facts, _ panes: [Pane<Key>]) -> Plan<Key> {
        var plan = Plan<Key>()
        let loading = panes.filter { $0.state == .loading }, live = panes.filter { $0.state == .live }
        guard f.connected, f.inFront, !f.lowPower, !f.hot, !f.lowData, !f.spent else {
            plan.drop = loading.map(\.key)
            plan.park = live.map(\.key)
            return plan
        }
        if f.oneLine && f.behind || f.tooSlow || f.strained {
            plan.drop = loading.map(\.key)
            return plan
        }
        var free = (f.oneLine || f.paid ? 1 : Limits.atOnce) - loading.count
        if f.ssh { free = min(free, Limits.liveOverSSH - loading.count - live.count) }
        var places = f.places, bytes = f.bytes
        var large = loading.count { ($0.snapshot ?? 0) > Limits.large }
        // A small one is whole before anything needs the link, and a cut one brought nothing.
        let small = { (p: Pane<Key>) in f.slow && p.snapshot.map { $0 <= Limits.cut } ?? false }
        for p in panes.filter(small) + panes.filter({ !small($0) }) where free > 0 && (p.state == .absent || p.state == .stale) {
            let isLarge = (p.snapshot ?? 0) > Limits.large
            guard p.tries < Limits.tries, !(isLarge && large >= Limits.largeAtOnce) else { continue }
            if p.state == .absent {
                let needs = max(p.memory ?? Limits.reserve, p.snapshot ?? 0)
                guard places > 0, bytes >= needs else { continue }
                places -= 1
                bytes -= needs
            } else {
                plan.drop.append(p.key)
            }
            if isLarge { large += 1 }
            plan.load.append(p.key)
            free -= 1
        }
        guard !plan.load.isEmpty else { return plan }
        plan.waits = true
        var start = f.usedAt + Limits.rest
        if f.oneLine { start = max(start, f.settledAt + Limits.rest, f.quietUntil) }
        if !f.ready || f.now < start {
            (plan.load, plan.drop) = ([], [])
            if f.ready { plan.again = start - f.now }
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

    /// One try to load a pane, until its outcome is known: its screen came, somebody here ended it, or it ended by itself.
    private struct Load {
        let began: TimeInterval
        var firstByte: TimeInterval?
        var bytes = 0
        /// It ended by itself, or its stream did later. Nobody can tell yet whether the connection did.
        var ended = false
    }
    /// What is known of a pane from before.
    private struct Known {
        var snapshot, memory: Int?
        var failures: [TimeInterval] = []
    }
    /// What one connection to a computer has shown.
    private struct Line {
        let serial: Int
        /// The last key, or the last cut that was no switch, and how many cuts there were.
        var quietFrom = -TimeInterval.infinity, cuts = 0
        /// It was too slow for a load, on the route of this many reports (`RexControl.pathReports`).
        var tooSlow: Int?
    }
    /// The tab on screen: the launch's, which was never waited for, one the person went to, or one that was current since.
    private enum Tab: Equatable { case first, next, current(since: TimeInterval) }

    private unowned let model: AppModel
    private var pool: TerminalHostPool { model.pool }
    private let limits = AheadPolicy.Limits.self
    /// Tests put their own here.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    private var loads: [Key: Load] = [:]
    private var known: [Key: Known] = [:]
    private var lines: [UUID: Line] = [:]
    private var paid = SlidingMeter()
    /// Since when the output of the panes ahead is counted (`TerminalHost.unseenOutput`).
    private var outputFrom = -TimeInterval.infinity
    private var usedAt = -TimeInterval.infinity
    private var tab = Tab.first
    private var strainedUntil = -TimeInterval.infinity
    /// There is something to load, and whether that is due in a moment.
    private var waits = false, due = false
    private var looks = false
    /// The one look by itself: at the next moment that changes anything.
    private var wake: DispatchWorkItem?

    init(model: AppModel) {
        self.model = model
        pool.onNews = { [weak self] in self?.lookSoon() }
        pool.onShows = { [weak self] in self?.opens() }
        pool.onEndedAhead = { [weak self] in self?.ended($0) }
        pool.onPressure = { [weak self] in
            guard let self else { return }
            self.strainedUntil = self.now() + self.limits.strained
        }
        pool.onUnseenBytes = { [weak self] in self?.came($1, for: $0, output: $2) }
    }

    // MARK: What the person does

    /// A touch or a key. What is due then waits until nothing was done for a while.
    func touched() { usedAt = now() }

    /// A key, a paste or a message: it would wait behind whatever loads on the same line.
    func typed(on computer: ServerConnection) {
        guard computer === server else { return }
        touched()
        change(computer) { $0.quietFrom = usedAt }
        guard isOneLine(computer), cutLoads() else { return }
        change(computer) { $0.cuts += 1 }
        lookSoon()
    }

    /// What was typed is answered.
    func typedIsOver() { if waits, wake == nil { lookSoon() } }

    /// Somebody goes to a tab, or a pane comes on screen. If it loads it goes on, and on the same line nothing else does.
    private func opens() {
        if tab != .first { tab = .next }
        if let server, isOneLine(server) { cutLoads() }
        lookSoon()
    }

    private func isOneLine(_ server: ServerConnection) -> Bool { server.control.linkIsSlow || server.config.ssh != nil }

    // MARK: The end of a load

    @discardableResult
    private func cutLoads() -> Bool {
        let running = loads.filter { !$0.value.ended }.keys
        for key in running { drop(key) }
        return !running.isEmpty
    }

    /// Nobody waits for the pane any more: no try of it, but data.
    private func drop(_ key: Key) {
        guard loads[key]?.ended != true else { return }
        if pool.dropAhead(key), loads.removeValue(forKey: key) != nil, pool.expensiveNetwork() { spend(limits.cut) }
    }

    /// The stream of a pane ended, and nobody here ended it. That is a try of the pane only if the same connection answers
    /// after it: the phone may lose every socket before it hears that it lost the connection. Nothing else loads meanwhile.
    private func ended(_ key: Key) {
        guard let server, server.id == key.server else { return loads[key] = nil }
        loads[key, default: Load(began: now())].ended = true
        let serial = server.connectionSerial
        Task { [weak self] in
            let answered = (try? await server.control.ping()) != nil
            guard let self else { return }
            self.loads[key] = nil
            if answered, server.connectionSerial == serial { self.known[key, default: Known()].failures.append(self.now()) }
            self.lookSoon()
        }
    }

    /// The loads that are over, whoever ended them.
    private func settleLoads() {
        let ahead = Set(pool.ahead)
        for (key, load) in loads where !load.ended {
            if let host = pool.hostToShow(for: key), host.hasScreen {
                loads[key] = nil
                (known[key, default: Known()].snapshot, known[key, default: Known()].memory) = (load.bytes, host.keptBytes)
            } else if !ahead.contains(key) {
                loads[key] = nil
            } else if load.firstByte == nil, now() - load.began >= limits.silent {
                ended(key)
                pool.dropAhead(key)
            }
        }
    }

    // MARK: What comes

    private func came(_ count: Int, for key: Key, output: Bool) {
        if pool.expensiveNetwork() { spend(count) }
        guard !output else { return wrote(count, key) }
        guard var load = loads[key] else { return }
        let time = now(), first = load.firstByte ?? time
        let grew = load.bytes <= limits.large && load.bytes + count > limits.large
        (load.firstByte, load.bytes) = (first, load.bytes + count)
        loads[key] = load
        if time - first >= limits.judged, Double(load.bytes) < Double(limits.least) * (time - first), let server {
            change(server) { $0.tooSlow = server.control.pathReports }
            lookSoon()
        }
        // Nobody could know its size before. The next one begins when another is whole.
        guard grew, loads.values.count(where: { $0.bytes > limits.large }) > limits.largeAtOnce else { return }
        known[key, default: Known()].snapshot = load.bytes
        // Not inside the stream's own work.
        DispatchQueue.main.async { [weak self] in
            self?.drop(key)
            self?.look()
        }
    }

    private func spend(_ count: Int) {
        paid.add(count, at: now())
        if isSpent { lookSoon() }
    }

    private var isSpent: Bool { pool.expensiveNetwork() && paid.total(at: now()) >= limits.paid }

    /// What the programs ahead write together has a bound where it costs the person something. The loudest is set aside.
    private func wrote(_ count: Int, _ key: Key) {
        guard server?.control.linkIsSlow == true || pool.expensiveNetwork() else { return }
        let hosts = pool.ahead.compactMap(pool.hostToShow)
        if now() - outputFrom >= limits.outputSpell {
            outputFrom = now()
            for host in hosts { host.unseenOutput = 0 }
        }
        pool.hostToShow(for: key)?.unseenOutput += count
        guard hosts.reduce(0, { $0 + $1.unseenOutput }) > limits.output else { return }
        outputFrom = -.infinity
        let loudest = hosts.max { $0.unseenOutput < $1.unseenOutput }
        DispatchQueue.main.async { if let loudest, loudest.isAhead { loudest.park() } }
    }

    // MARK: Looking

    /// The server of the tab on screen.
    private var server: ServerConnection? { model.front.selection.flatMap { model.server($0.serverID) } }

    private func line(_ server: ServerConnection) -> Line {
        lines[server.id].flatMap { $0.serial == server.connectionSerial ? $0 : nil } ?? Line(serial: server.connectionSerial)
    }

    private func change(_ server: ServerConnection, _ body: (inout Line) -> Void) {
        var line = line(server)
        body(&line)
        lines[server.id] = line
    }

    func lookSoon() {
        guard !looks else { return }
        looks = true
        DispatchQueue.main.async { [weak self] in if self?.looks == true { self?.look() } }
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
        var panes: [String: Key] = [:]
        for w in view.windows {
            guard let pane = ActivePane.of(w, phone: model.focusedPane[w.id]), let block = w.block(pane), server.drawsAsTerminal(block),
                  !server.transferring.contains(pane), server.currentMeta(pane)?.exited != true else { continue }
            panes[w.id] = Key(server: server.id, session: sel.sessionID, block: pane)
        }
        let agents = NextAgent.stops(model.front).filter { $0.server.id == server.id && $0.key.sessionID == sel.sessionID }.map(\.key.windowID)
        let recent = model.recentTabs.filter { $0.serverID == server.id && $0.sessionID == sel.sessionID }.map(\.windowID)
        return AheadPolicy.order(view.windows.map(\.id), shown: sel.windowID, agents: agents, recent: recent).compactMap { panes[$0] }
    }

    private func facts(_ server: ServerConnection, _ shown: [TerminalHost]) -> AheadPolicy.Facts {
        let time = now(), room = pool.room, line = line(server), control = server.control
        var f = AheadPolicy.Facts()
        f.connected = control.state == .connected && !control.holdsData && !server.isSample && control.serverRevision >= RexAPI.snapshotAtHello
        f.inFront = pool.inFront && !model.lock.hides
        (f.lowPower, f.hot) = pool.power()
        f.lowData = model.network?.snapshot.constrained ?? false
        (f.paid, f.spent) = (pool.expensiveNetwork(), isSpent)
        (f.slow, f.ssh) = (control.linkIsSlow, server.config.ssh != nil)
        f.tooSlow = f.slow && line.tooSlow == control.pathReports
        f.strained = time < strainedUntil
        f.behind = !shown.allSatisfy { $0.hasScreen && $0.stream.isCurrent }
        f.ready = !shown.isEmpty && !f.behind && !control.inputActivity.busy
        (f.now, f.usedAt) = (time, usedAt)
        if case .current(let since) = tab { f.settledAt = since }
        f.quietUntil = line.quietFrom + (line.cuts > 0 ? limits.cooldowns[min(line.cuts, limits.cooldowns.count) - 1] : limits.typing)
        f.places = room.panes
        f.bytes = room.bytes - loads.values.reduce(0) { $0 + max(limits.reserve, $1.bytes) }
        return f
    }

    private func state(_ key: Key, _ ahead: Set<Key>) -> AheadPolicy.State {
        if loads[key] != nil { return .loading }
        guard let host = pool.hostToShow(for: key) else { return .absent }
        if !ahead.contains(key) { return .opened }
        return host.isParked ? host.waitsAhead ? .parked : .stale : .live
    }

    func look() {
        looks = false
        wake?.cancel()
        wake = nil
        settleLoads()
        // One of a computer that is away says nothing of the link.
        let shown = pool.shown.filter { !$0.paneClosed && $0.stream.control.state == .connected }
        if !shown.isEmpty, shown.allSatisfy(\.stream.isCurrent) {
            if tab == .first { tab = .current(since: -.infinity) } else if tab == .next { tab = .current(since: now()) }
        }
        let keys = panes(), since = now() - limits.spell
        pool.aheadOrder = keys
        // A tab that closed or moved, another session, another computer.
        for key in pool.ahead where !keys.contains(key) { drop(key) }
        known = known.filter { keys.contains($0.key) || $0.value.failures.contains { $0 > since } }
        (waits, due) = (false, false)
        if let server {
            if !server.control.linkIsSlow, line(server).tooSlow != nil { change(server) { $0.tooSlow = nil } }
            let facts = facts(server, shown), ahead = Set(pool.ahead)
            let plan = AheadPolicy.plan(facts, keys.map { key in
                let before = known[key]
                return AheadPolicy.Pane(key: key, state: state(key, ahead), tries: before?.failures.count { $0 > since } ?? 0,
                                        snapshot: loads[key]?.bytes ?? before?.snapshot, memory: before?.memory)
            })
            for key in plan.drop where loads[key] == nil { drop(key) }
            // The loads may be why it fell behind: they would be cut and start again in turn. Not so for a tab that is new.
            if !plan.drop.isEmpty, plan.load.isEmpty, cutLoads(), facts.behind, tab != .next {
                change(server) { ($0.quietFrom, $0.cuts) = (now(), $0.cuts + 1) }
            }
            for key in plan.park { pool.hostToShow(for: key)?.park() }
            for key in plan.load { load(key, on: server) }
            waits = plan.waits
            due = waits && (plan.again ?? 0) <= limits.rest && !shown.isEmpty && shown.allSatisfy(\.hasScreen)
            let silent = loads.values.filter { $0.firstByte == nil && !$0.ended }.map { $0.began + limits.silent - now() }.min()
            if let next = [plan.again, silent].compactMap({ $0 }).min() {
                let work = DispatchWorkItem { [weak self] in self?.look() }
                wake = work
                DispatchQueue.main.asyncAfter(deadline: .now() + next, execute: work)
            }
        }
        // With more news already, the next look says it.
        for server in model.servers where !looks && !wantsLink(of: server) { server.looksAgain() }
    }

    private func load(_ key: Key, on server: ServerConnection) {
        pool.openAhead(key) {
            HostFactory(server: server, sessionID: key.session, blockID: key.block, model: model, pool: pool, prefs: model.prefs,
                        theme: model.prefs.theme, appWindow: nil).make(ahead: true)
        }
        loads[key] = Load(began: now())
    }

    // MARK: Who waits for it

    /// On a slow link the computer's own reads wait while this is true: the open session's tabs load, or will in a moment.
    /// Its end is told (`ServerConnection.looksAgain`).
    func wantsLink(of server: ServerConnection) -> Bool {
        if looks { look() }
        return server === self.server && server.control.linkIsSlow && (due || !loads.isEmpty)
    }
}
