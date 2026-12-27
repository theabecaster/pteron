import Foundation
import GlanceModel
import RexKit

/// How `GlanceActions` reaches one pane: it reads the pane's status and types into it.
@MainActor
protocol ActionChannel: AnyObject {
    /// The label of the pane's session. Nil when it couldn't be read.
    func label(session: String) async -> String?
    /// The pane's status records, by id, read from the server now. Nil when it couldn't be read.
    func statuses(session: String, block: String) async -> [String: ProgramStatus]?
    /// The agent the app knows in the pane, for a record that names none. Nil when it knows none.
    func kind(block: String) -> AgentKind?
    /// Types `text`, once. `limit`: how long it may wait to leave before it is dropped.
    /// `mayWrite` is asked as the last thing before the text is handed over: false types
    /// nothing and answers `.unsent`.
    func write(_ text: String, session: String, block: String, within limit: TimeInterval,
               mayWrite: @escaping @MainActor () -> Bool) async -> TerminalStream.Delivery
    /// The job is over.
    func close()
}

/// Answers an action from the watch, a notification or an agent's row: Enter or Interrupt
/// for one agent (docs/glance.md, Actions from the wrist). Owned by `AppModel`; `GlanceBridge` hands it each message.
///
/// For each action, in order:
/// 1. it reads the pane's status from the server, now;
/// 2. `ActionGuard` passes it only while the agent still waits, on the same status record, for
///    the same thing the watch showed, in the very report the watch showed, since the same
///    words can be asked again;
/// 3. it types once. A write that left is never sent again, whatever came of it, and an action
///    that reaches the phone twice is answered from memory.
///
/// One wait is answered once, whoever asks: the watch and a notification's action both come
/// here, and for `answeredFor` after a write left for a wait, another action for that same
/// wait types nothing. The agent's status needs a moment to change after a key, and until
/// then a second Enter would pass the guard and land on whatever the agent asks next.
///
/// It starts no server and opens no pane. With the app in front it uses the server's live
/// connection, and the pane's own input queue when the pane is on screen. Otherwise (the system
/// woke the app for the message) it uses one short connection that attaches to the pane's
/// session alone, which Rex asks for before it answers for a pane.
@MainActor
final class GlanceActions {
    struct Parts {
        var sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64(max($0, 0) * 1_000_000_000)) }
        /// The longest the status read may take.
        var readLimit: TimeInterval = 5
        /// The longest the write may wait to leave, behind what was typed on the phone.
        var leaveLimit: TimeInterval = 3
        /// The longest to wait for the write's answer, from when it was asked for.
        var answerLimit: TimeInterval = 8
        var now: @Sendable () -> Date = { Date() }
        /// How long a wait counts as answered after a write for it left.
        var answeredFor: TimeInterval = 15
    }

    /// How an action ended, for a caller that must tell these apart (a notification, which
    /// is removed, put back or left alone). The watch gets a `WatchActionResult` (`handle`).
    enum Answer: Equatable, Sendable {
        /// This call did the work, or waited for the one that did and nothing was typed.
        case fresh(WatchActionResult)
        /// The same tap again (`WatchAction.id`): the answer it had, from memory.
        case repeated(WatchActionResult)
        /// Another action answered this same wait a moment ago: nothing was typed for this one.
        case answered
    }

    /// The way to the action's pane. Nil: the server is not one of the app's. Set by `AppModel`.
    var channel: @MainActor (WatchAction) -> ActionChannel? = { _ in nil }
    /// False where the app must type nothing (a launch that shows made-up state).
    var enabled: @MainActor () -> Bool = { false }
    /// Require Face ID is on: nothing is typed for the watch or a notification. Neither shows
    /// what it would answer, so a tap there is one from before the setting.
    var refuses: @MainActor () -> Bool = { false }
    /// A test launch's session label (`-autoOpen <label>`): only that session's panes are typed into.
    var only: @MainActor () -> String? = { nil }

    private let parts: Parts
    /// The actions taken, by id, with their answer once there is one. The newest `memory`.
    private var answers: [String: WatchActionResult?] = [:]
    private var order: [String] = []
    static let memory = 64
    /// The waits a write left for, and when (`waitKey`). Kept for `answeredFor`.
    private var answered: [String: Date] = [:]
    /// The waits an action is under way for: the report it names, and the later actions that
    /// wait for its answer.
    private var running: [String: (at: String?, waiting: [CheckedContinuation<WatchActionResult, Never>])] = [:]

    init(parts: Parts = Parts()) {
        self.parts = parts
    }

    /// A message from the watch, as bytes. Bytes that are no action this app reads type nothing.
    func answer(_ data: Data) async -> WatchActionResult {
        guard let action = WatchActionWire.action(from: data) else { return .changed }
        return await handle(action)
    }

    /// What the watch is told. A wait another action just answered no longer waits for this
    /// one: `changed`, the watch's word for that.
    func handle(_ action: WatchAction, mayWrite: @escaping @MainActor () -> Bool = { true }) async -> WatchActionResult {
        switch await take(action, mayWrite: mayWrite) {
        case .fresh(let result), .repeated(let result): result
        case .answered: .changed
        }
    }

    /// `mayWrite` is asked right before the write, and again by the connection as the last
    /// thing before the text is handed over: false types nothing. It is how a caller whose
    /// time has run out (a notification's action in the background) stops a run that is
    /// still reading.
    func take(_ action: WatchAction, mayWrite: @escaping @MainActor () -> Bool = { true }) async -> Answer {
        await take(action, from: .message, mayWrite: mayWrite)
    }

    /// An action the person took in this app, on an agent's row: the same reading, guard and one
    /// write, and the same hold after another action for that wait. `enabled` and `only` are
    /// about messages from outside; `channel` holds this one to what the row showed. `working`:
    /// an Interrupt for an agent that works, not one that waits.
    func takeFromApp(_ action: WatchAction, working: Bool, through channel: ActionChannel) async -> Answer {
        await take(action, from: .app(channel, working: working), mayWrite: { true })
    }

    /// Who asks for an action.
    private enum Sender {
        /// The watch, or a notification.
        case message
        case app(ActionChannel, working: Bool)
    }

    private func take(_ action: WatchAction, from sender: Sender, mayWrite: @escaping @MainActor () -> Bool) async -> Answer {
        // The same tap again: never typed twice. One still on its way may have typed.
        if let known = answers[action.id] { return .repeated(known ?? .unconfirmed) }
        remember(action.id)
        let key = Self.waitKey(action.target)
        // Another action for this wait is under way: its answer decides, and this one never
        // types. If that one typed, this wait is answered; if not, this one failed as it did.
        // Only a refusal of another report (`Target.at`) says nothing about this one.
        while let under = running[key] {
            let first = await withCheckedContinuation { running[key]?.waiting.append($0) }
            if first == .changed, under.at != action.target.at { continue }
            let typed = Self.left(first)
            answers[action.id] = .some(typed ? .changed : first)
            return typed ? .answered : .fresh(first)
        }
        let now = parts.now()
        answered = answered.filter { now.timeIntervalSince($0.value) < parts.answeredFor && now >= $0.value }
        // Another action answered this wait a moment ago.
        if answered[key] != nil {
            answers[action.id] = .some(.changed)
            return .answered
        }
        running[key] = (action.target.at, [])
        let result = await run(action, from: sender, mayWrite: mayWrite)
        answers[action.id] = .some(result)
        if Self.left(result) { answered[key] = parts.now() }
        for waiting in running.removeValue(forKey: key)?.waiting ?? [] { waiting.resume(returning: result) }
        #if DEBUG
        // To check on a simulator what the phone did: `eventMessage CONTAINS "GLANCE_ACTION"`.
        NSLog("GLANCE_ACTION %@ %@", action.kind.rawValue, result.rawValue)
        #endif
        return .fresh(result)
    }

    /// True when a write left the phone for this answer: the computer took it, or nobody
    /// knows whether it did.
    static func left(_ result: WatchActionResult) -> Bool {
        result == .sent || result == .unconfirmed
    }

    /// Names a wait whoever asks about it: the server, the pane, the record and the fingerprint.
    /// Not the report: after a key the agent may tell the answered wait once more, so for
    /// `answeredFor` the same words are held back in any report.
    static func waitKey(_ target: WatchAction.Target) -> String {
        [target.server, target.block, target.record, target.fp].joined(separator: "\u{0}")
    }

    private func remember(_ id: String) {
        answers[id] = .some(nil)
        order.append(id)
        if order.count > Self.memory { answers[order.removeFirst()] = nil }
    }

    private func run(_ action: WatchAction, from sender: Sender, mayWrite: @escaping @MainActor () -> Bool) async -> WatchActionResult {
        let channel: ActionChannel
        var label: String?
        var working = false
        switch sender {
        case .message:
            guard enabled(), !refuses(), let way = self.channel(action) else { return .changed }
            channel = way
            label = only()
        case .app(let way, let works):
            channel = way
            working = works
        }
        defer { channel.close() }
        let target = action.target
        let limit = parts.readLimit
        if let label {
            let found = await within(limit) { await channel.label(session: target.session) }
            guard let found else { return .unreachable }
            guard found == label else { return .changed }
        }
        let read = await within(limit) { await channel.statuses(session: target.session, block: target.block) }
        guard let statuses = read else { return .unreachable }
        let current = Self.current(statuses)
        guard working ? ActionGuard.allowsWhileWorking(action, current: current) : ActionGuard.allows(action, current: current),
              let text = Self.text(action.kind, Self.top(statuses)?.status.app, channel.kind(block: target.block), working: working)
        else { return .changed }
        guard mayWrite() else { return .unreachable }
        // Asked again: the setting may have been turned on while the pane was read.
        if case .message = sender, refuses() { return .changed }
        // From here on nothing is tried twice.
        let leave = parts.leaveLimit
        let delivery = await within(parts.answerLimit) {
            await channel.write(text, session: target.session, block: target.block, within: leave, mayWrite: mayWrite)
        }
        switch delivery {
        case .delivered: return .sent
        case .unsent: return .unreachable
        case .refused: return .changed
        case .unknown, .partial, nil: return .unconfirmed
        }
    }

    /// What an action types into an agent's pane. Interrupt's key is the agent's: the
    /// one the record just read names, else the one the app knows in the pane. Nil when no one
    /// key does it.
    static func text(_ kind: WatchAction.Kind, _ app: String?, _ known: AgentKind?, working: Bool) -> String? {
        switch kind {
        case .enter: "\r"
        case .interrupt: AgentInterrupt.key(for: app.flatMap(AgentKind.fromApp) ?? known, working: working)
        }
    }

    /// The pane's top status record, as the snapshot's writer picks it.
    private static func top(_ statuses: [String: ProgramStatus]) -> (id: String, status: ProgramStatus)? {
        var meta = BlockMeta()
        meta.statuses = statuses
        return GlanceSource.topRecord(meta)
    }

    /// The same record as the guard compares it.
    static func current(_ statuses: [String: ProgramStatus]) -> ActionGuard.Current? {
        var meta = BlockMeta()
        meta.statuses = statuses
        return GlanceSource.current(meta)
    }

    /// Which of the work and the limit ended first. Used on the main actor only.
    @MainActor
    private final class Race {
        var over = false
    }

    /// `work`'s value, or nil when it took longer than `limit`. `work` goes on by itself then;
    /// what it gives is dropped.
    private func within<T>(_ limit: TimeInterval, _ work: @escaping @MainActor () async -> T?) async -> T? {
        let race = Race()
        let sleep = parts.sleep
        return await withCheckedContinuation { (done: CheckedContinuation<T?, Never>) in
            Task { @MainActor in
                let value = await work()
                guard !race.over else { return }
                race.over = true
                done.resume(returning: value)
            }
            Task { @MainActor in
                await sleep(limit)
                guard !race.over else { return }
                race.over = true
                done.resume(returning: nil)
            }
        }
    }
}

/// The server's live connection, with the app in front. A pane that is on screen has a running
/// stream, and the text goes through that stream's queue, behind what was typed on the phone.
/// A pane that isn't has no stream and nothing queued: one call on the same connection.
@MainActor
final class LiveActionChannel: ActionChannel {
    private let server: ServerConnection
    /// For an action from an agent's row: why it may not be typed now, nil when it may
    /// (`AgentRowGuard.refusal`). Asked before and after the read, and right before the write, in
    /// place of comparing the records: a working agent's words change all the time.
    private let refusal: (@MainActor () -> TerminalStream.Delivery?)?
    /// The pane's top record as `statuses` read it, which is what the action was allowed for,
    /// and the count of the pane's news when that read was sent.
    private var read: ActionGuard.Current?
    private var news: Int?

    init(_ server: ServerConnection, refusal: (@MainActor () -> TerminalStream.Delivery?)? = nil) {
        self.server = server
        self.refusal = refusal
    }

    func label(session: String) async -> String? {
        server.sessions.first { $0.id == session }?.label ?? ""
    }

    func statuses(session: String, block: String) async -> [String: ProgramStatus]? {
        // Refused: no status, which the guard refuses too. Out of reach: no answer.
        if let no = refusal?() { return no == .refused ? [:] : nil }
        news = server.statusNews[block]
        let statuses = await ActionCalls.statuses(server.control, session: current(session, block), block: block)
        if let statuses { server.actionRead(block, statuses) }
        if let no = refusal?() { return no == .refused ? [:] : nil }
        read = statuses.flatMap(GlanceActions.current)
        return statuses
    }

    /// The session that holds the pane now: a snapshot or a notification names the session of
    /// when it was written, and the pane's tab may have moved to another since.
    private func current(_ session: String, _ block: String) -> String {
        server.session(holding: block) ?? session
    }

    func kind(block: String) -> AgentKind? { server.currentMeta(block)?.agentKind }

    /// How long typing on the phone stays behind an Esc (`TerminalStream.sendOnce`).
    static let escapeSettle = Duration.milliseconds(50)

    func write(_ text: String, session: String, block: String, within limit: TimeInterval,
               mayWrite: @escaping @MainActor () -> Bool) async -> TerminalStream.Delivery {
        // An event may bring another report after the read, the longer the more the text waits
        // behind what was typed on the phone, which may be the answer. Then nothing is typed. An
        // event that only catches up with the read is no news.
        var movedOn = false
        let still: @MainActor () -> Bool = { [self] in
            if let refusal {
                let no = refusal()
                movedOn = no == .refused
                return no == nil && mayWrite()
            }
            movedOn = server.statusNews[block] != news && GlanceSource.current(server.currentMeta(block)) != read
            return !movedOn && mayWrite()
        }
        guard let stream = server.control.stream(block: block) else {
            let delivery = await ActionCalls.write(server.control, text, session: current(session, block), block: block, mayWrite: still)
            return movedOn ? .refused : delivery
        }
        guard still() else { return movedOn ? .refused : .unsent }
        return await withCheckedContinuation { done in
            stream.sendOnce(text: text, within: .milliseconds(Int(limit * 1000)), still: still,
                            settle: text == AgentInterrupt.escape ? Self.escapeSettle : .zero) {
                done.resume(returning: movedOn ? .refused : $0)
            }
        }
    }

    func close() {}
}

/// One short control connection, made for one action while the app is not in front: hello, one
/// `session.attach` for the pane's session (Rex answers for a pane only on a connection attached
/// to its session), the status read, at most one write, a clean close. It is no server of the
/// app's: it asks for no session list, no events of the whole server and no data stream, so no
/// pane is opened, claimed or resized, and its label carries no device id, so no Beacon takes it
/// for this iPhone having the app open. One attempt: a connection that fails is not made again.
@MainActor
final class OneShotActionChannel: ActionChannel {
    private let control: RexControl
    private var connecting: Task<Bool, Never>?
    /// The attach of each session asked for, made once. False: the server refused it.
    private var attaching: [String: Task<Bool?, Never>] = [:]

    init(address: String, client: ClientInfo) {
        control = RexControl(address: address, client: client)
    }

    /// The same job over a connection made elsewhere: the sample computer's
    /// (`RexControl(sample:)`), which never touches the network.
    init(control: RexControl) {
        self.control = control
    }

    /// Connects at the first call. False when it couldn't.
    private func connected() async -> Bool {
        if connecting == nil {
            connecting = Task { [control] in
                do {
                    try await control.connect()
                    return true
                } catch {
                    // `RexControl` would go on retrying: this job gets one attempt.
                    control.disconnect()
                    return false
                }
            }
        }
        return await connecting?.value ?? false
    }

    func label(session: String) async -> String? {
        guard await connected(), let r = try? await control.call("session.list") else { return nil }
        return r.arr("sessions").first { $0.str("session_id") == session }?.str("label") ?? ""
    }

    /// Attaches to the session, once. True: attached. False: the server refused (the session is
    /// gone). Nil: the connection failed.
    private func attached(_ session: String) async -> Bool? {
        guard await connected() else { return nil }
        if attaching[session] == nil {
            attaching[session] = Task { [control] in
                do {
                    try await control.call("session.attach", ["session_id": session])
                    return true
                } catch {
                    return TerminalStream.Delivery(failure: error) == .refused ? false : nil
                }
            }
        }
        return await attaching[session]?.value ?? nil
    }

    func statuses(session: String, block: String) async -> [String: ProgramStatus]? {
        // A session that is gone has no status: the guard then refuses.
        guard let attached = await attached(session) else { return nil }
        guard attached else { return [:] }
        return await ActionCalls.statuses(control, session: session, block: block)
    }

    func kind(block: String) -> AgentKind? { nil }

    func write(_ text: String, session: String, block: String, within limit: TimeInterval,
               mayWrite: @escaping @MainActor () -> Bool) async -> TerminalStream.Delivery {
        guard await attached(session) == true else { return .unsent }
        return await ActionCalls.write(control, text, session: session, block: block, mayWrite: mayWrite)
    }

    func close() {
        // Ends whatever still waits on it, and never retries.
        control.invalidate()
    }
}

/// The channel to a computer the app already knows it can't reach (its connection is dormant, or
/// the tunnel breaker is open): it opens nothing and every answer is the one a failed connection
/// gives.
@MainActor
final class UnreachableActionChannel: ActionChannel {
    func label(session: String) async -> String? { nil }

    func statuses(session: String, block: String) async -> [String: ProgramStatus]? { nil }

    func kind(block: String) -> AgentKind? { nil }

    func write(_ text: String, session: String, block: String, within limit: TimeInterval,
               mayWrite: @escaping @MainActor () -> Bool) async -> TerminalStream.Delivery { .unsent }

    func close() {}
}

/// The two block calls an action makes.
@MainActor
enum ActionCalls {
    static func statuses(_ control: RexControl, session: String, block: String) async -> [String: ProgramStatus]? {
        let r: JSONObject
        do {
            r = try await control.blockCall("com.superlogical.terminal.program_status", session: session, block: block)
        } catch {
            // The server answered that it can't (the pane is gone): it has no status. Anything
            // else is a connection that failed.
            return TerminalStream.Delivery(failure: error) == .refused ? [:] : nil
        }
        var out: [String: ProgramStatus] = [:]
        for rec in r.arr("records") { out[rec.str("id") ?? ""] = ProgramStatus(rec) }
        return out
    }

    /// One `terminal.write`. Whatever it throws, it is not called again. `mayWrite` is asked
    /// with nothing between its answer and the call: false, and nothing is sent.
    static func write(_ control: RexControl, _ text: String, session: String, block: String,
                      mayWrite: @MainActor () -> Bool = { true }) async -> TerminalStream.Delivery {
        guard mayWrite() else { return .unsent }
        do {
            try await control.blockCall("com.superlogical.terminal.write", session: session, block: block, args: ["data": text])
            return .delivered
        } catch {
            return TerminalStream.Delivery(failure: error)
        }
    }
}
