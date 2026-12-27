import Foundation
import RexKit

/// Whether Beacon keeps its computer awake while an agent works (`helper_status.keep_awake`).
/// The field is there only from a Beacon that can say it, for a person with a phone registered
/// there: without it there is no switch.
struct KeepAwake: Equatable, Sendable {
    enum Why: String, Sendable { case working, battery, idle }

    /// The computer has a way to stay awake, and has not refused it.
    var can: Bool
    /// The switch: one for the computer, whoever turned it.
    var on: Bool
    /// The computer is kept awake now.
    var holding = false
    var why = Why.idle

    init(can: Bool, on: Bool, holding: Bool = false, why: Why = .idle) {
        self.can = can
        self.on = on
        self.holding = holding
        self.why = why
    }

    init?(status: JSONObject) {
        guard let said = status.obj("keep_awake"), let on = said.bool("on") else { return nil }
        self.init(can: said.bool("can") ?? false, on: on, holding: said.bool("holding") ?? false,
                  why: said.str("why").flatMap(Why.init) ?? .idle)
    }

    /// One that can't any more can still be switched off.
    var offered: Bool { can || on }

    /// The line under the computer's address. Nil when there is nothing to say.
    var line: String? {
        guard on else { return nil }
        if holding { return "Kept awake: an agent is working" }
        return why == .battery ? "Not kept awake on battery" : nil
    }
}

/// What a computer's Beacon says of the computer itself: Keep Awake, and whether it is busy. Kept
/// apart from `HelperVersion`, so a change here draws no notification row again. Each reading
/// belongs to the connection it was made on.
///
/// `read` is the one place that asks a Beacon for its status, for these and for its version
/// (`answered`): one request per computer at a time, shared by everyone who wants it meanwhile, and
/// none while the app is in the background. Never on a timer.
@MainActor
@Observable
final class ComputerReadings {
    /// How old the busy word may get before a chooser that opens asks again, and before it is no
    /// longer shown.
    static let askAfter: TimeInterval = 60
    static let shownFor: TimeInterval = 300
    /// A status asked for this recently does for a page that opens and for the return to the front.
    static let recent: TimeInterval = 5
    /// The wait before one more look after switching on: Beacon needs a moment to take hold.
    static let settleAfter: TimeInterval = 2

    /// How a change of the switch ended.
    enum Change: Equatable { case done, failed, unavailable, unknown }

    private struct Awake { var state: KeepAwake; var connection: Int }
    /// `busy` is nil when the computer didn't say; it is asked again no sooner for that.
    private struct Load { var busy: Bool?; var at: Date; var connection: Int }

    /// What a question was asked under. An answer counts only while that still holds.
    struct Ticket: Equatable {
        fileprivate var connection: Int?
        fileprivate var beacon: Int
        fileprivate var turn: Int
    }

    /// The last request for a computer's status, whatever came of it. `task` while it is under way.
    private struct Attempt { var ticket: Ticket; var at: Date; var task: Task<Bool, Never>? }

    /// The Beacon to ask. `registered`: it holds this phone, so what it says of that counts.
    struct Beacon { var client: String; var registered: Bool }

    private var awake: [UUID: Awake] = [:]
    private var loads: [UUID: Load] = [:]
    /// Computers whose switch is on its way.
    private(set) var changing: Set<UUID> = []
    /// Counts a computer's new connections and changes of its Beacon: a screen that shows its
    /// readings asks again when it moves.
    private(set) var looks: [UUID: Int] = [:]

    /// The Beacon to ask on a computer, once it proved who it is. The registrar sets it.
    @ObservationIgnored var beacon: @MainActor (UUID) async -> Beacon? = { _ in nil }
    /// The app is not in the background. The registrar sets it, and the two below.
    @ObservationIgnored var inFront: @MainActor () -> Bool = { true }
    /// A Beacon gave its status.
    @ObservationIgnored var answered: @MainActor (UUID, Beacon, JSONObject) -> Void = { _, _, _ in }
    /// A Beacon gave none: it may have left with nothing to tell the app.
    @ObservationIgnored var unanswered: @MainActor (UUID, Beacon) async -> Void = { _, _ in }
    @ObservationIgnored private let channel: HelperChannel
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let sleep: @MainActor (TimeInterval) async -> Void
    @ObservationIgnored private var beacons: [UUID: Int] = [:]
    /// Moves when the switch is turned and when that is answered: a status asked for before says
    /// nothing of the switch.
    @ObservationIgnored private var turns: [UUID: Int] = [:]
    @ObservationIgnored private var connections: [UUID: Int] = [:]
    @ObservationIgnored private var attempts: [UUID: Attempt] = [:]

    init(channel: HelperChannel, now: @escaping @MainActor () -> Date, sleep: @escaping @MainActor (TimeInterval) async -> Void) {
        self.channel = channel
        self.now = now
        self.sleep = sleep
    }

    // MARK: What is shown

    /// Nil: no switch and no line.
    func keepAwake(_ id: UUID) -> KeepAwake? {
        guard let a = awake[id], a.connection == channel.connection(id), a.state.offered else { return nil }
        return a.state
    }

    /// False also when it isn't known, or was read too long ago.
    func busy(_ id: UUID) -> Bool {
        guard let l = loads[id], l.connection == channel.connection(id), age(l.at) < Self.shownFor else { return false }
        return l.busy == true
    }

    private func age(_ at: Date) -> TimeInterval {
        let age = now().timeIntervalSince(at)
        // The clock was set back: nothing is known of the age.
        return age < 0 ? .infinity : age
    }

    // MARK: What happened

    /// The computer is synced: news when it is on a new connection.
    func synced(_ id: UUID) {
        guard let connection = channel.connection(id), connections[id] != connection else { return }
        connections[id] = connection
        looks[id, default: 0] += 1
    }

    /// Another Beacon may be there now, or none.
    func beaconChanged(_ id: UUID) {
        beacons[id, default: 0] += 1
        looks[id, default: 0] += 1
        awake[id] = nil
        loads[id] = nil
    }

    func forget(_ id: UUID) {
        beaconChanged(id)
        looks[id] = nil
        connections[id] = nil
        attempts[id] = nil
    }

    // MARK: Reading

    func ticket(_ id: UUID) -> Ticket {
        Ticket(connection: channel.connection(id), beacon: beacons[id] ?? 0, turn: turns[id] ?? 0)
    }

    private func holds(_ t: Ticket, _ id: UUID) -> Bool {
        t.connection != nil && t.connection == channel.connection(id) && t.beacon == beacons[id] ?? 0
    }

    /// Takes what a `helper_status` says, asked for under `ticket`.
    func take(_ status: JSONObject, from id: UUID, _ ticket: Ticket) {
        guard holds(ticket, id), let connection = ticket.connection else { return }
        loads[id] = Load(busy: status.obj("load")?.bool("busy"), at: now(), connection: connection)
        guard ticket.turn == turns[id] ?? 0 else { return }
        let state = KeepAwake(status: status)
        if awake[id]?.state != state || awake[id]?.connection != connection {
            awake[id] = state.map { Awake(state: $0, connection: connection) }
        }
    }

    /// The last request, while it still says something: on this connection, to this Beacon.
    private func attempt(_ id: UUID) -> Attempt? { attempts[id].flatMap { holds($0.ticket, id) ? $0 : nil } }

    /// Asks the computer's Beacon for its status, or joins the request that is under way. Not in the
    /// background, not without a connection, and not when the last request, answered or not, is
    /// `unlessWithin` seconds old or less. `afterChange`: something changed at the Beacon just now,
    /// so a request from before is waited for and doesn't count. True with an answer.
    @discardableResult
    func read(_ id: UUID, unlessWithin: TimeInterval? = nil, afterChange: Bool = false) async -> Bool {
        if afterChange, let running = attempt(id)?.task { _ = await running.value }
        guard inFront(), channel.connection(id) != nil else { return false }
        if let last = attempt(id) {
            if let running = last.task { return await running.value }
            if let unlessWithin, age(last.at) <= unlessWithin { return false }
        }
        let ticket = ticket(id)
        let task = Task { await self.ask(id, ticket) }
        attempts[id] = Attempt(ticket: ticket, at: now(), task: task)
        return await task.value
    }

    /// The request itself. Without an answer the switch isn't known, and goes.
    private func ask(_ id: UUID, _ ticket: Ticket) async -> Bool {
        defer { if attempts[id]?.ticket == ticket { attempts[id]?.task = nil } }
        if let beacon = await beacon(id), holds(ticket, id) {
            guard inFront() else {
                // Nothing was asked: the return to the front asks.
                if attempts[id]?.ticket == ticket { attempts[id] = nil }
                return false
            }
            if case .success(let status) = await channel.perform(id, relay: beacon.client, action: "helper_status", args: [:], timeout: 5000) {
                guard holds(ticket, id) else { return false }
                take(status, from: id, ticket)
                answered(id, beacon, status)
                return true
            }
            if holds(ticket, id) { await unanswered(id, beacon) }
        }
        if holds(ticket, id), ticket.turn == turns[id] ?? 0, awake[id] != nil { awake[id] = nil }
        return false
    }

    /// A chooser between these connected computers can be seen: the ones whose busy word is due
    /// are asked. With one computer there is nothing to choose.
    func refreshLoads(_ ids: [UUID]) async {
        guard ids.count > 1 else { return }
        for (id, l) in loads where age(l.at) >= Self.shownFor { loads[id] = nil }
        await withTaskGroup(of: Void.self) { g in
            for id in ids {
                g.addTask { await self.read(id, unlessWithin: Self.askAfter) }
            }
        }
    }

    // MARK: The switch

    /// Turns Keep Awake on a computer. What is shown follows Beacon's answer, never the tap; when
    /// there is none, Beacon is asked how the switch stands, and when that fails too, nothing is
    /// shown. Nil: a change is already on its way.
    func setKeepAwake(_ id: UUID, on: Bool) async -> Change? {
        guard !changing.contains(id) else { return nil }
        changing.insert(id)
        defer { changing.remove(id) }
        turns[id, default: 0] += 1
        let ticket = ticket(id)
        guard let relay = await beacon(id)?.client, holds(ticket, id) else {
            await read(id)
            return .failed
        }
        let answer = await channel.perform(id, relay: relay, action: "set_keep_awake", args: ["on": on], timeout: 10_000)
        turns[id, default: 0] += 1
        guard holds(ticket, id), let connection = ticket.connection else { return .unknown }
        if case .success(let reply) = answer, let now = reply.bool("on") {
            let before = awake[id]?.state
            // Switched off, it lets go at once. Switched on, what it does is the next look's to say.
            awake[id] = Awake(state: KeepAwake(can: before?.can ?? now, on: now, holding: now && before?.holding == true,
                                               why: now ? before?.why ?? .idle : .idle), connection: connection)
            if now { lookOnceMore(id) }
            return now == on ? .done : .failed
        }
        guard await read(id, afterChange: true) else {
            awake[id] = nil
            return .unknown
        }
        guard let state = keepAwake(id) else { return .unavailable }
        return state.on == on ? .done : .failed
    }

    private func lookOnceMore(_ id: UUID) {
        let ticket = ticket(id), sleep = sleep
        Task { [weak self] in
            await sleep(Self.settleAfter)
            guard let self, self.holds(ticket, id), ticket.turn == self.turns[id] ?? 0 else { return }
            await self.read(id, afterChange: true)
        }
    }
}
