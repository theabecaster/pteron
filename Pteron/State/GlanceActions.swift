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
    /// The agent the app knows in the pane (`BlockMeta.provenKind`), for a record that names none.
    /// Nil when it knows none.
    func kind(block: String) -> AgentKind?
    /// The pane as it is now, for a reply. Nil when its status couldn't be read.
    func look(session: String, block: String) async -> PaneLook?
    /// Types `text`, once. `limit`: how long it may wait to leave before it is dropped.
    /// `mayWrite` is asked as the last thing before the text is handed over: false types
    /// nothing and answers `.unsent`. `leaving` is called right after a yes: from then on the
    /// text may have been typed.
    func write(_ text: String, session: String, block: String, within limit: TimeInterval,
               mayWrite: @escaping @MainActor () -> Bool, leaving: @escaping @MainActor () -> Void) async -> TerminalStream.Delivery
    /// The job is over.
    func close()
}

extension ActionChannel {
    func write(_ text: String, session: String, block: String, within limit: TimeInterval,
               mayWrite: @escaping @MainActor () -> Bool) async -> TerminalStream.Delivery {
        await write(text, session: session, block: block, within: limit, mayWrite: mayWrite, leaving: {})
    }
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
/// A reply to a finished agent (`reply`) goes the same way, with its own guard and two writes.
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
        /// The longest a reply may take in all, inside the system's time for the background.
        var replyLimit: TimeInterval = 20
        /// The longest one look at the pane may take.
        var lookLimit: TimeInterval = 8
        /// How often the pane is looked at for the pasted reply, and the pause between two looks.
        var echoLooks = 8
        var echoPause: TimeInterval = 0.3
        /// Text half typed at the computer is cleared only if it stays the same for this long.
        var clearPause: TimeInterval = 1
        /// And only with this much of `replyLimit` left, for the reply to follow.
        var clearRoom: TimeInterval = 10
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

    /// The way to an action's pane, and whether a tap on a notification asks for it. Nil: the server is not one
    /// of the app's. Set by `AppModel`.
    var channel: @MainActor (WatchAction.Target, _ fromNotification: Bool) -> ActionChannel? = { _, _ in nil }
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
    func take(_ action: WatchAction, fromNotification: Bool = false, mayWrite: @escaping @MainActor () -> Bool = { true }) async -> Answer {
        await take(action, from: .message(notification: fromNotification), mayWrite: mayWrite)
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
        case message(notification: Bool)
        case app(ActionChannel, working: Bool)
    }

    private func take(_ action: WatchAction, from sender: Sender, mayWrite: @escaping @MainActor () -> Bool) async -> Answer {
        let answer = await once(action.id, for: action.target) { await self.run(action, from: sender, mayWrite: mayWrite) }
        #if DEBUG
        // To check on a simulator what the phone did: `eventMessage CONTAINS "GLANCE_ACTION"`.
        if case .fresh(let result) = answer { NSLog("GLANCE_ACTION %@ %@", action.kind.rawValue, result.rawValue) }
        #endif
        return answer
    }

    /// Runs `work` once for each id, and not at all for a wait that was answered a moment ago.
    private func once(_ id: String, for target: WatchAction.Target, _ work: () async -> WatchActionResult) async -> Answer {
        // The same tap again: never typed twice. One still on its way may have typed.
        if let known = answers[id] { return .repeated(known ?? .unconfirmed) }
        remember(id)
        let key = Self.waitKey(target)
        // Another action for this wait is under way: its answer decides, and this one never
        // types. If that one typed, this wait is answered; if not, this one failed as it did.
        // Only a refusal of another report (`Target.at`) says nothing about this one.
        while let under = running[key] {
            let first = await withCheckedContinuation { running[key]?.waiting.append($0) }
            if first == .changed, under.at != target.at { continue }
            let typed = Self.left(first)
            answers[id] = .some(typed ? .changed : first)
            return typed ? .answered : .fresh(first)
        }
        let now = parts.now()
        answered = answered.filter { now.timeIntervalSince($0.value) < parts.answeredFor && now >= $0.value }
        // Another action answered this wait a moment ago.
        if answered[key] != nil {
            answers[id] = .some(.changed)
            return .answered
        }
        running[key] = (target.at, [])
        let result = await work()
        answers[id] = .some(result)
        if Self.left(result) { answered[key] = parts.now() }
        for waiting in running.removeValue(forKey: key)?.waiting ?? [] { waiting.resume(returning: result) }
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
        case .message(let notification):
            guard enabled(), !refuses(), let way = self.channel(action.target, notification) else { return .changed }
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
        // Asked again: the setting may have been turned on while the pane was read, or while the text waits.
        var may = mayWrite
        if case .message = sender {
            if refuses() { return .changed }
            may = { [refuses] in !refuses() && mayWrite() }
        }
        guard may() else { return .unreachable }
        // From here on nothing is tried twice.
        let leave = parts.leaveLimit
        let delivery = await within(parts.answerLimit) {
            await channel.write(text, session: target.session, block: target.block, within: leave, mayWrite: may)
        }
        switch delivery {
        case .delivered: return .sent
        case .unsent: return .unreachable
        case .refused: return .changed
        case .unknown, .partial, nil: return .unconfirmed
        }
    }

    // MARK: A reply

    /// How a reply ended.
    enum ReplyEnd: Equatable, Sendable {
        /// Typed, with its Return, and the computer took both.
        case sent
        /// Nothing was typed: the pane no longer shows that result, or not that agent.
        case movedOn
        /// Nothing was typed: the pane has no agent's report any more, or is closed.
        case gone
        /// Nothing was typed: the computer couldn't be reached in time.
        case unreachable
        /// Nothing was typed: the computer didn't tell what must be known first.
        case unsure
        /// Nothing was typed: the cursor doesn't stand in the agent's own field, as far as the app knows it.
        case noPrompt
        /// Nothing was typed: something else is written in the field and can't be cleared safely, or
        /// is on its way there from this phone.
        case written
        /// The keys that clear the field left, and nothing of the reply was typed. `seen`: the field was
        /// seen to be empty after them. Else nobody knows whether they cleared it.
        case cleared(seen: Bool)
        /// Nothing was typed: the agent would take it as a command, or offer a list that Return picks from.
        case command
        /// Nothing was typed: something else was typed for this result a moment ago.
        case answered
        /// Nothing was typed: Require Face ID is on.
        case locked
        /// The text was typed. Its Return was held back.
        case typed
        /// It left and no answer came: nobody knows what was typed.
        case unknown

        fileprivate var result: WatchActionResult {
            switch self {
            case .sent: .sent
            case .movedOn, .gone, .unsure, .noPrompt, .written, .cleared, .command, .answered, .locked: .changed
            case .unreachable: .unreachable
            case .typed, .unknown: .unconfirmed
            }
        }

        /// For a reply that waited for another action on the same result, or came again.
        fileprivate init(_ answer: Answer) {
            switch answer {
            case .answered, .repeated: self = .answered
            case .fresh(.unreachable): self = .unreachable
            case .fresh: self = .movedOn
            }
        }
    }

    /// Types `text` (`ReplyText.clean`) as a message to the agent whose result `target` names.
    ///
    /// The pane is looked at first: the result still stands (`ReplyGuard`), the agent that
    /// reported it is in front with the cursor in its own field and nothing written there
    /// (`AgentPrompt`), and it takes a paste as one block. Text that somebody left half typed there is
    /// cleared first (`clear`). The text goes as such a paste. Then the
    /// pane is looked at until that field shows the text, and only while all of that still holds
    /// Return goes, as a write of its own. Each is written once at most, and none
    /// once anything else was typed there on this phone since before the first look.
    ///
    /// `mayWrite` is asked before each write; `leaving` is called as the text leaves,
    /// `clearing` as the keys leave that clear the field (false) and once it is seen to be empty
    /// (true), and `found` with the agent, once it is known to be the one that reported the result.
    func reply(_ text: String, id: String, to target: WatchAction.Target, mayWrite: @escaping @MainActor () -> Bool,
               leaving: @escaping @MainActor () -> Void, clearing: @escaping @MainActor (_ seen: Bool) -> Void = { _ in },
               found: @escaping @MainActor (FrontProgram) -> Void = { _ in }) async -> ReplyEnd {
        var end: ReplyEnd?
        let answer = await once(id, for: target) {
            let e = await self.runReply(text, to: target, mayWrite: mayWrite, leaving: leaving, clearing: clearing, found: found)
            end = e
            return e.result
        }
        return end ?? ReplyEnd(answer)
    }

    private func runReply(_ text: String, to target: WatchAction.Target, mayWrite: @escaping @MainActor () -> Bool,
                          leaving: @escaping @MainActor () -> Void, clearing: @escaping @MainActor (_ seen: Bool) -> Void,
                          found: @escaping @MainActor (FrontProgram) -> Void) async -> ReplyEnd {
        guard !refuses() else { return .locked }
        guard enabled(), let channel = channel(target, true) else { return .movedOn }
        defer { channel.close() }
        let session = target.session, block = target.block
        let latest = parts.now().addingTimeInterval(parts.replyLimit)
        func rest(_ limit: TimeInterval) -> TimeInterval { min(limit, latest.timeIntervalSince(parts.now())) }
        // Set once this run no longer waits for a write: one that is still queued never leaves.
        let end = Race()
        let may: @MainActor () -> Bool = { [parts, refuses] in !end.over && parts.now() < latest && !refuses() && mayWrite() }
        func look() async -> PaneLook? { await within(rest(parts.lookLimit)) { await channel.look(session: session, block: block) } }

        if let label = only() {
            let found = await within(rest(parts.readLimit)) { await channel.label(session: session) }
            guard let found else { return .unreachable }
            guard found == label else { return .movedOn }
        }
        guard let first = await look() else { return .unreachable }
        guard !first.inputWaits else { return .written }
        guard !first.statuses.isEmpty else { return .gone }
        guard ReplyGuard.allows(target, current: Self.current(first.statuses)) else { return .movedOn }
        guard let status = Self.top(first.statuses)?.status, status.owner != nil, let front = first.front,
              let takesPaste = first.takesPaste, let screen = first.screen else { return .unsure }
        guard takesPaste, front.reported(status), let agent = front.agent else { return .movedOn }
        found(front.front)
        let field = AgentPrompt(screen, of: agent), half = AgentPrompt.halfTyped(screen, of: agent)
        guard field != nil || half != nil else { return .noPrompt }
        guard field?.isEmpty == true || half != nil else { return .written }
        guard !ReplyText.isCommand(text) else { return .command }

        let paste = String(decoding: GhosttyInputMirror.paste(text, bracketed: true), as: UTF8.self)
        guard !paste.isEmpty else { return .unsure }
        let leave = parts.leaveLimit
        /// The same result still stands, and the same program is in front, as at the first look, and it
        /// is still the one that reported the result: the guard doesn't compare the record's owner.
        func same(_ now: PaneLook) -> Bool {
            guard ReplyGuard.allows(target, current: Self.current(now.statuses)), let status = Self.top(now.statuses)?.status else { return false }
            return now.front == front && front.reported(status) && now.takesPaste == true
        }

        // Somebody's text stands in the field. It goes only if nobody is typing there now: a second
        // look must find the very same. What is typed after that look and before the keys arrive is
        // lost with it. The keys go once, and the reply only into a field that is seen to be empty.
        var cleared: ReplyEnd?
        if let half, field?.isEmpty != true {
            // Asked again as the keys leave: the second look, and what waits before them, take time too.
            let room: @MainActor () -> Bool = { [parts] in latest.timeIntervalSince(parts.now()) >= parts.clearRoom }
            guard room() else { return .written }
            await parts.sleep(parts.clearPause)
            guard may(), let again = await look() else { return refuses() ? .locked : .unreachable }
            guard same(again) else { return .movedOn }
            guard again.screen.flatMap({ AgentPrompt.halfTyped($0, of: agent) }) == half else { return .written }
            var late = false
            let keys = await within(rest(parts.answerLimit)) {
                await channel.write(half.keys, session: session, block: block, within: leave, mayWrite: {
                    late = !room()
                    return !late && may()
                }, leaving: {
                    cleared = .cleared(seen: false)
                    clearing(false)
                })
            }
            guard keys == .delivered else {
                end.over = true
                return cleared ?? (keys == .refused ? .movedOn : refuses() ? .locked : late ? .written : .unreachable)
            }
            // Until the field is empty it may only hold what the look before found there, or less of it.
            // All else may be somebody typing. A look into the middle of the agent's drawing can't be
            // told from that, and ends it too.
            var empty = false, last = half
            for n in 0..<parts.echoLooks where !empty {
                if n > 0 { await parts.sleep(parts.echoPause) }
                guard may(), let now = await look(), same(now), let screen = now.screen else { return .cleared(seen: false) }
                empty = AgentPrompt(screen, of: agent)?.isEmpty == true
                if empty { continue }
                guard let left = AgentPrompt.halfTyped(screen, of: agent), last.shrinks(to: left) else { return .cleared(seen: false) }
                last = left
            }
            guard empty else { return .cleared(seen: false) }
            cleared = .cleared(seen: true)
            clearing(true)
        }

        var out = false
        let pasted = await within(rest(parts.answerLimit)) {
            await channel.write(paste, session: session, block: block, within: leave, mayWrite: may) {
                out = true
                leaving()
            }
        }
        switch pasted {
        case .delivered: break
        case .refused: return cleared ?? .movedOn
        // The setting may have been turned on while the pane was read.
        case .unsent: return cleared ?? (refuses() ? .locked : .unreachable)
        case .unknown, .partial: return .unknown
        case nil:
            end.over = true
            return out ? .unknown : cleared ?? .unreachable
        }

        var shown = false
        for n in 0..<parts.echoLooks where !shown {
            if n > 0 { await parts.sleep(parts.echoPause) }
            guard may(), let now = await look(), same(now) else { return .typed }
            shown = now.screen.flatMap { AgentPrompt($0, of: agent) }?.holds(text) ?? false
        }
        guard shown else { return .typed }
        let entered = await within(rest(parts.answerLimit)) {
            await channel.write("\r", session: session, block: block, within: leave, mayWrite: may)
        }
        end.over = true
        switch entered {
        case .delivered: return .sent
        case .unsent, .refused: return .typed
        case .unknown, .partial, nil: return .unknown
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
    /// How much was typed in the pane on this phone, counted before the job first read the pane, and
    /// with what the job itself wrote since. Nil: a job that read nothing, whose one key stands for itself.
    private var typed: Int?
    /// The program in front as the app had heard of it before the look, and as the look read it.
    private var front: (heard: FrontProgram, pid: Int?)?

    init(_ server: ServerConnection, refusal: (@MainActor () -> TerminalStream.Delivery?)? = nil) {
        self.server = server
        self.refusal = refusal
    }

    func label(session: String) async -> String? {
        server.sessions.first { $0.id == session }?.label ?? ""
    }

    func statuses(session: String, block: String) async -> [String: ProgramStatus]? {
        if typed == nil { typed = server.control.inputActivity.typed(in: block) }
        // Refused: no status, which the guard refuses too. Out of reach: no answer.
        if let no = refusal?() { return no == .refused ? [:] : nil }
        news = server.statusNews[block]
        let session = current(session, block)
        let statuses = await ActionCalls.statuses(server.control, session: session, block: block) { [self] in
            _ = try? await server.readView(session, attaching: true)
            news = server.statusNews[block]
        }
        if let statuses { server.actionRead(block, statuses) }
        if let no = refusal?() { return no == .refused ? [:] : nil }
        read = statuses.flatMap(GlanceActions.current)
        return statuses
    }

    func look(session: String, block: String) async -> PaneLook? {
        let session = current(session, block)
        let control = server.control
        if typed == nil {
            await control.inputActivity.settle(block, within: ActionCalls.settleLimit)
            typed = control.inputActivity.typed(in: block)
            if control.inputActivity.busy(in: block) { return PaneLook(statuses: [:], inputWaits: true) }
        }
        let heard = FrontProgram(server.currentMeta(block))
        async let rest = ActionCalls.look(control, session: session, block: block)
        guard let statuses = await statuses(session: session, block: block) else { return nil }
        var look = await rest
        look.statuses = statuses
        front = (heard, look.front?.pid)
        return look
    }

    /// The session that holds the pane now: a snapshot or a notification names the session of
    /// when it was written, and the pane's tab may have moved to another since.
    private func current(_ session: String, _ block: String) -> String {
        server.session(holding: block) ?? session
    }

    func kind(block: String) -> AgentKind? { server.currentMeta(block)?.provenKind }

    /// How long typing on the phone stays behind an Esc (`TerminalStream.sendOnce`).
    static let escapeSettle = Duration.milliseconds(50)

    func write(_ text: String, session: String, block: String, within limit: TimeInterval,
               mayWrite: @escaping @MainActor () -> Bool, leaving: @escaping @MainActor () -> Void) async -> TerminalStream.Delivery {
        // An event may bring another report after the read, the longer the more the text waits
        // behind what was typed on the phone, which may be the answer. Then nothing is typed. An
        // event that only catches up with the read is no news.
        var movedOn = false
        let still: @MainActor () -> Bool = { [self] in
            // A message for this pane is being saved, and goes first. Or the person typed here since,
            // through whatever stream, or what they typed arrived in part: this was not meant for that.
            let activity = server.control.inputActivity
            if activity.expects(in: block) || typed.map({ $0 != activity.typed(in: block) }) == true {
                movedOn = true
                return false
            }
            if let refusal {
                let no = refusal()
                movedOn = no == .refused
                return no == nil && mayWrite()
            }
            movedOn = server.statusNews[block] != news && GlanceSource.current(server.currentMeta(block)) != read
            // The same for the program in front, where the job looked at it.
            if let front {
                let now = FrontProgram(server.currentMeta(block))
                if now != front.heard, now.pid != front.pid || now.exited { movedOn = true }
            }
            return !movedOn && mayWrite()
        }
        guard let stream = server.control.stream(block: block) else {
            // The pane may come on screen before the answer: what is typed there waits for it.
            let delivery = await server.control.inputActivity.writePast(block) {
                await ActionCalls.write(server.control, text, session: current(session, block), block: block, mayWrite: still, leaving: leaving)
            }
            return movedOn ? .refused : delivery
        }
        guard still() else { return movedOn ? .refused : .unsent }
        // The stream counts this text too, as it takes it. `still` is asked again after that.
        typed? += 1
        return await withCheckedContinuation { done in
            stream.sendOnce(text: text, within: .milliseconds(Int(limit * 1000)), still: {
                guard still() else { return false }
                leaving()
                return true
            }, settle: text == AgentInterrupt.escape ? Self.escapeSettle : .zero) {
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
/// for this iPhone having the app open. One attempt: a connection that fails or drops is not made again.
@MainActor
final class OneShotActionChannel: ActionChannel {
    private let control: RexControl
    private var connecting: Task<Bool, Never>?
    /// The attach of each session asked for, made once. False: the server refused it.
    private var attaching: [String: Task<Bool?, Never>] = [:]
    /// What is typed on this phone over the app's own connection, which this one can't see: the
    /// person may open the app and type in the pane while this job runs. Nil: not known.
    private let activity: @MainActor () -> InputActivity?
    /// The same, before the job first read the pane. Nil: it read nothing, or that isn't known.
    private var typedBefore: Int?

    /// `control`: a connection made for this job, which isn't connected yet.
    init(control: RexControl, activity: @escaping @MainActor () -> InputActivity?) {
        self.control = control
        self.activity = activity
    }

    /// The same for the sample computer's (`RexControl(sample:)`), which never touches the network.
    convenience init(control: RexControl) {
        self.init(control: control) { control.inputActivity }
    }

    /// Connects at the first call. False when it couldn't.
    private func connected() async -> Bool {
        if connecting == nil {
            // `RexControl` would go on retrying, also after a drop: this job gets one attempt.
            control.triesOnce = true
            connecting = Task { [control] in
                do {
                    try await control.connect()
                    return true
                } catch {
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
        if typedBefore == nil { typedBefore = activity()?.typed(in: block) }
        // A session that is gone has no status: the guard then refuses.
        guard let attached = await attached(session) else { return nil }
        guard attached else { return [:] }
        return await ActionCalls.statuses(control, session: session, block: block)
    }

    func look(session: String, block: String) async -> PaneLook? {
        if typedBefore == nil {
            let activity = activity()
            await activity?.settle(block, within: ActionCalls.settleLimit)
            // Not known: no count is ever equal to this one.
            typedBefore = activity?.typed(in: block) ?? -1
            if activity?.busy(in: block) == true { return PaneLook(statuses: [:], inputWaits: true) }
        }
        guard let attached = await attached(session) else { return nil }
        guard attached else { return PaneLook(statuses: [:]) }
        let control = control
        async let rest = ActionCalls.look(control, session: session, block: block)
        guard let statuses = await ActionCalls.statuses(control, session: session, block: block) else { return nil }
        var look = await rest
        look.statuses = statuses
        return look
    }

    func kind(block: String) -> AgentKind? { nil }

    func write(_ text: String, session: String, block: String, within limit: TimeInterval,
               mayWrite: @escaping @MainActor () -> Bool, leaving: @escaping @MainActor () -> Void) async -> TerminalStream.Delivery {
        guard await attached(session) == true else { return .unsent }
        var other = false
        let call = { [self] in
            await ActionCalls.write(control, text, session: session, block: block, mayWrite: { [self] in
                let activity = activity()
                if let typedBefore, activity?.typed(in: block) != typedBefore { other = true }
                // A message for this pane is being saved, and goes first.
                if activity?.expects(in: block) == true { other = true }
                return !other && mayWrite()
            }, leaving: leaving)
        }
        isWriting = true
        // The person may open the app and the pane before the answer: what is typed there waits for it.
        let delivery = if let activity = activity() { await activity.writePast(block, call) } else { await call() }
        isWriting = false
        if isClosing { control.invalidate() }
        return other ? .refused : delivery
    }

    /// A write is out, and the job has ended meanwhile (`close`).
    private var isWriting = false
    private var isClosing = false
    /// How long the connection may outlast its job for a write that is out.
    var writeLimit = Duration.seconds(30)

    /// Ends whatever still waits on the connection, and never retries. But what is typed in the pane waits for a write that is
    /// out, also when the job no longer does: then the connection lasts until that is answered, no pong comes, or
    /// `writeLimit` is over.
    func close() {
        guard isWriting else { return control.invalidate() }
        isClosing = true
        control.checkLiveness()
        Task { [control, writeLimit] in
            try? await Task.sleep(for: writeLimit)
            control.invalidate()
        }
    }
}

/// The channel to a computer the app already knows it can't reach (its connection is dormant, or
/// the tunnel breaker is open): it opens nothing and every answer is the one a failed connection
/// gives.
@MainActor
final class UnreachableActionChannel: ActionChannel {
    func label(session: String) async -> String? { nil }

    func statuses(session: String, block: String) async -> [String: ProgramStatus]? { nil }

    func look(session: String, block: String) async -> PaneLook? { nil }

    func kind(block: String) -> AgentKind? { nil }

    func write(_ text: String, session: String, block: String, within limit: TimeInterval,
               mayWrite: @escaping @MainActor () -> Bool, leaving: @escaping @MainActor () -> Void) async -> TerminalStream.Delivery { .unsent }

    func close() {}
}

/// The block calls an action makes.
@MainActor
enum ActionCalls {
    /// How long a reply waits for what was typed on this phone to reach the pane, before it looks.
    static let settleLimit = Duration.seconds(2)

    /// `attach` attaches the session to this connection. A new one may be refused as it isn't yet (`conflict`):
    /// then the read, which changes nothing, is asked once more after it.
    static func statuses(_ control: RexControl, session: String, block: String,
                         attach: (@MainActor () async -> Void)? = nil) async -> [String: ProgramStatus]? {
        let r: JSONObject
        do {
            r = try await control.blockCall("com.superlogical.terminal.program_status", session: session, block: block)
        } catch {
            if let attach, (error as? RexError)?.code == "conflict" {
                await attach()
                return await statuses(control, session: session, block: block)
            }
            // The server answered that it can't (the pane is gone): it has no status. Anything
            // else is a connection that failed.
            return TerminalStream.Delivery(failure: error) == .refused ? [:] : nil
        }
        var out: [String: ProgramStatus] = [:]
        for rec in r.arr("records") { out[rec.str("id") ?? ""] = ProgramStatus(rec) }
        return out
    }

    /// Everything of a look but the statuses, asked at once.
    static func look(_ control: RexControl, session: String, block: String) async -> PaneLook {
        async let front = Self.front(control, session: session, block: block)
        async let takesPaste = Self.takesPaste(control, session: session, block: block)
        async let screen = Self.screen(control, session: session, block: block)
        return await PaneLook(statuses: [:], front: front, takesPaste: takesPaste, screen: screen)
    }

    private static func front(_ control: RexControl, session: String, block: String) async -> PaneLook.Program? {
        (try? await control.blockCall("com.superlogical.terminal.process", session: session, block: block)).flatMap(PaneLook.Program.init)
    }

    private static func takesPaste(_ control: RexControl, session: String, block: String) async -> Bool? {
        guard let r = try? await control.blockCall("com.superlogical.terminal.modes", session: session, block: block) else { return nil }
        return r.arr("modes").first { $0.int("number") == 2004 && $0.bool("ansi") != true }?.bool("set")
    }

    /// How much of the end of a pane's output a look reads, as escape sequences: a full screen.
    static let screenWindow = 64 * 1024

    private static func screen(_ control: RexControl, session: String, block: String) async -> ScreenRows? {
        guard let size = try? await control.blockCall("com.superlogical.terminal.size", session: session, block: block),
              let cols = size.int("columns"), let rows = size.int("rows"),
              let first = try? await control.blockCall("com.superlogical.terminal.format", session: session, block: block,
                                                       args: ["format": "vt", "trim": false, "extra_cursor": true, "max_bytes": screenWindow]),
              var vt = first.str("content") else { return nil }
        // Without an id it is all there is. Else the screen is its end, with the cursor last.
        if let id = first.int("id"), let total = first.int("total") {
            let from = max(0, total - screenWindow)
            // A limit counts the text as JSON writes it, where an escape takes six bytes.
            guard let end = try? await control.blockCall("com.superlogical.terminal.blob_read", session: session, block: block,
                                                         args: ["id": id, "offset": from, "max_bytes": 6 * screenWindow]),
                  let data = end.str("data") else { return nil }
            // A read that starts inside a character has a U+FFFD for each byte of its rest.
            let broken = data.unicodeScalars.prefix { $0 == "\u{FFFD}" }.count
            guard end.bool("eof") ?? (from + data.utf8.count - 2 * broken >= total) else { return nil }
            vt = data
            if from > 0 {
                // From the first whole row on, which must be above the screen: the cursor's place counts from there.
                guard let cut = data.utf8.firstIndex(of: 0x0a) else { return nil }
                vt = String(data[data.utf8.index(after: cut)...])
                guard vt.utf8.count(where: { $0 == 0x0a }) >= rows - 1 else { return nil }
            }
        }
        return GhosttyInputRows.read(vt: vt, cols: cols, rows: rows)
    }

    /// One `terminal.write`. Whatever it throws, it is not called again. `mayWrite` is asked
    /// with nothing between its answer and the call: false, and nothing is sent.
    static func write(_ control: RexControl, _ text: String, session: String, block: String,
                      mayWrite: @MainActor () -> Bool, leaving: @MainActor () -> Void) async -> TerminalStream.Delivery {
        guard mayWrite() else { return .unsent }
        leaving()
        do {
            try await control.blockCall("com.superlogical.terminal.write", session: session, block: block, args: ["data": text])
            return .delivered
        } catch {
            return TerminalStream.Delivery(failure: error)
        }
    }
}
