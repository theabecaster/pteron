import Foundation
import GlanceModel
@testable import RexKit
import Testing
@testable import Pteron

/// An action from the watch, on the phone: the status is read first, the guard decides, and
/// one write goes out at most, on a connection that starts no server.
@MainActor
@Suite struct GlanceActionsTests {
    static let terminal = "com.superlogical.terminal"
    static let write = "\(terminal).write"
    static let status = "\(terminal).program_status"

    static let fp = ActionGuard.fingerprint(state: "blocked", kind: "permission", message: "Run it?")
    static let target = WatchAction.Target(server: "server", session: "session:1", block: "block:1a", record: "claude", fp: fp)
    static let waiting: JSONObject = ["id": "claude", "app": "claude", "state": "blocked", "kind": "permission", "msg": "Run it?"]

    static func action(_ kind: WatchAction.Kind = .enter, id: String = UUID().uuidString, target: WatchAction.Target = target) -> WatchAction {
        WatchAction(id: id, kind: kind, target: target)
    }

    /// A stand-in channel that records what was asked of it.
    @MainActor
    final class FakeChannel: ActionChannel {
        var calls: [String] = []
        var label: String? = "zz-test"
        var records: [String: ProgramStatus]? = ["claude": ProgramStatus(GlanceActionsTests.waiting)]
        var delivery = TerminalStream.Delivery.delivered
        /// Calls that never answer.
        var silent: Set<String> = []
        var written: [String] = []

        private func hang() async { await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in } }

        func label(session: String) async -> String? {
            calls.append("label")
            if silent.contains("label") { await hang() }
            return label
        }

        func statuses(session: String, block: String) async -> [String: ProgramStatus]? {
            calls.append("status")
            if silent.contains("status") { await hang() }
            return records
        }

        var known: AgentKind?
        func kind(block: String) -> AgentKind? { known }

        /// What each look at the pane finds, in turn; the last one stays.
        var looks: [PaneLook?] = []
        /// Runs as each look ends.
        var afterLook: (() -> Void)?
        func look(session: String, block: String) async -> PaneLook? {
            calls.append("look")
            if silent.contains("look") { await hang() }
            defer { afterLook?() }
            return looks.count > 1 ? looks.removeFirst() : looks.first ?? nil
        }

        /// Runs before the write asks whether it may.
        var beforeWrite: (() -> Void)?
        /// Runs once the computer has the text, before the app hears of it.
        var afterWrite: (() -> Void)?
        /// The answers to the writes, in turn; then `delivery`.
        var deliveries: [TerminalStream.Delivery] = []

        func write(_ text: String, session: String, block: String, within limit: TimeInterval,
                   mayWrite: @escaping @MainActor () -> Bool, leaving: @escaping @MainActor () -> Void) async -> TerminalStream.Delivery {
            beforeWrite?()
            // As the real connections do: asked as the last thing before the text leaves.
            guard mayWrite() else { return .unsent }
            leaving()
            calls.append("write")
            written.append(text)
            afterWrite?()
            if silent.contains("write") { await hang() }
            return deliveries.isEmpty ? delivery : deliveries.removeFirst()
        }

        func close() { calls.append("close") }
    }

    /// A clock the test moves. Read from the actions' `@Sendable` clock and written by the
    /// test, both on the main actor only, so the lock is never contended; it is there
    /// because the closure's type can't say so.
    final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)

        var now: Date {
            lock.lock()
            defer { lock.unlock() }
            return date
        }

        func advance(_ seconds: TimeInterval) {
            lock.lock()
            date.addTimeInterval(seconds)
            lock.unlock()
        }
    }

    private func actions(_ channel: FakeChannel?, only: String? = nil, enabled: Bool = true, clock: TestClock? = nil) -> GlanceActions {
        // Limits that pass at once, so a call that never answers ends the test quickly.
        var parts = GlanceActions.Parts(sleep: { _ in try? await Task.sleep(nanoseconds: 50_000_000) })
        if let clock { parts.now = { clock.now } }
        let a = GlanceActions(parts: parts)
        a.channel = { _, _ in channel }
        a.enabled = { enabled }
        a.only = { only }
        return a
    }

    // MARK: The order, and one write

    @Test func itReadsTheStatusThenTypesOnceThenCloses() async {
        let channel = FakeChannel()
        let result = await actions(channel).handle(Self.action(.enter))
        #expect(result == .sent)
        #expect(channel.calls == ["status", "write", "close"])
        #expect(channel.written == ["\r"])
    }

    @Test func interruptTypesTheKeyOfTheAgentThatWaits() async {
        // The agent the record names, else the one the app knows in the pane, else none: a
        // program nobody knows (an installer at a prompt) gets Control-C, not a typed Esc.
        let cases: [(app: String?, known: AgentKind?, key: String)] = [
            ("claude", nil, "\u{1b}"), ("codex", nil, "\u{1b}"), ("opencode", nil, "\u{1b}"), ("aider", nil, "\u{03}"),
            ("aider", .claude, "\u{03}"), (nil, .claude, "\u{1b}"), ("installer", nil, "\u{03}"), (nil, nil, "\u{03}"),
            ("pi", nil, "\u{1b}"), ("qwen-code", nil, "\u{1b}"), (nil, .pi, "\u{1b}"),
        ]
        for c in cases {
            let channel = FakeChannel()
            var record = Self.waiting
            record["app"] = c.app
            channel.records = ["claude": ProgramStatus(record)]
            channel.known = c.known
            #expect(await actions(channel).handle(Self.action(.interrupt)) == .sent)
            #expect(channel.written == [c.key], "\(c)")
        }
    }

    @Test func aCallerWhoseTimeRanOutStopsTheWriteAfterTheRead() async {
        // Asked once, after the status was read and the guard passed, right before the write.
        let channel = FakeChannel()
        var asked: [[String]] = []
        let result = await actions(channel).handle(Self.action()) {
            asked.append(channel.calls)
            return false
        }
        #expect(result == .unreachable)
        #expect(asked == [["status"]])
        #expect(channel.calls == ["status", "close"] && channel.written.isEmpty)
        // A wait that changed is refused before it is asked at all.
        let changed = FakeChannel()
        changed.records = [:]
        #expect(await actions(changed).handle(Self.action()) { Issue.record("asked"); return false } == .changed)
        // True, and by default: typed.
        let open = FakeChannel()
        #expect(await actions(open).handle(Self.action()) { true } == .sent)
        #expect(open.written == ["\r"])
    }

    @Test func theConnectionAsksOnceMoreAsTheLastThingBeforeTheTextLeaves() async {
        // Time that runs out after the first question and before the text is handed over:
        // the connection's own question stops it.
        let channel = FakeChannel()
        var asked = 0
        let result = await actions(channel).handle(Self.action()) {
            asked += 1
            return asked == 1
        }
        #expect(asked == 2)
        #expect(result == .unreachable)
        #expect(channel.written.isEmpty && channel.calls == ["status", "close"])
        // The one call both real connections make: refused, it sends nothing and reaches no server.
        let control = RexControl(address: "https://unused.example.ts.net", client: ClientInfo(name: "t", version: "0", label: "t"))
        #expect(await ActionCalls.write(control, "\r", session: "session:1", block: "block:1a", mayWrite: { false }, leaving: {}) == .unsent)
        #expect(control.state != .connected)
    }

    // MARK: One wait is answered once, whoever asks

    @Test func aWaitThatWasJustAnsweredIsNotAnsweredAgainByAnotherAction() async {
        let clock = TestClock()
        let channel = FakeChannel()
        let a = actions(channel, clock: clock)
        #expect(await a.take(Self.action(.enter)) == .fresh(.sent))
        // Another tap, from anywhere, for the same wait: the pane still reads `blocked`,
        // because the agent's status has not caught up, and nothing is typed.
        clock.advance(3)
        #expect(await a.take(Self.action(.enter)) == .answered)
        #expect(await a.take(Self.action(.interrupt)) == .answered)
        // The watch hears that the agent no longer waits for this.
        #expect(await a.handle(Self.action(.enter)) == .changed)
        #expect(channel.written == ["\r"])
        #expect(channel.calls == ["status", "write", "close"])
        // Another wait is not held back: another pane, another record, other words.
        for other in [WatchAction.Target(server: "server", session: "session:1", block: "block:2b", record: "claude", fp: Self.fp),
                      WatchAction.Target(server: "other", session: "session:1", block: "block:1a", record: "claude", fp: Self.fp)] {
            #expect(await a.take(Self.action(target: other)) == .fresh(.sent), "\(other)")
        }
        // After the hold the pane's status decides again.
        clock.advance(GlanceActions.Parts().answeredFor)
        #expect(await a.take(Self.action(.enter)) == .fresh(.sent))
        #expect(GlanceActions.Parts().answeredFor == 15)
    }

    @Test func aWriteNobodyKnowsTheEndOfHoldsTheWaitToo() async {
        let clock = TestClock()
        let channel = FakeChannel()
        channel.delivery = .unknown
        let a = actions(channel, clock: clock)
        #expect(await a.take(Self.action()) == .fresh(.unconfirmed))
        #expect(await a.take(Self.action()) == .answered)
        #expect(channel.calls.filter { $0 == "write" }.count == 1)
    }

    @Test func aWriteThatNeverLeftHoldsNothing() async {
        for (delivery, result) in [(TerminalStream.Delivery.unsent, WatchActionResult.unreachable), (.refused, .changed)] {
            let channel = FakeChannel()
            channel.delivery = delivery
            let a = actions(channel, clock: TestClock())
            #expect(await a.take(Self.action()) == .fresh(result))
            // The next tap is tried in its own right.
            channel.delivery = .delivered
            #expect(await a.take(Self.action()) == .fresh(.sent), "\(delivery)")
        }
        // A wait that changed, or a status that can't be read: nothing left, nothing held.
        let unread = FakeChannel()
        unread.records = nil
        let b = actions(unread, clock: TestClock())
        #expect(await b.take(Self.action()) == .fresh(.unreachable))
        unread.records = ["claude": ProgramStatus(Self.waiting)]
        #expect(await b.take(Self.action()) == .fresh(.sent))
    }

    @Test func twoActionsForOneWaitAtTheSameTimeTypeOnce() async {
        // The second arrives while the first still reads the status: it waits for the
        // first's answer and never types.
        // Both start on the main actor, in this order: the second's first turn comes before
        // the first's read answers. (`async let` starts each off the main actor, and on a busy
        // machine the second could reach it only after the first had finished.)
        let channel = FakeChannel()
        let a = actions(channel, clock: TestClock())
        let first = Task { @MainActor in await a.take(Self.action(.enter)) }
        let second = Task { @MainActor in await a.take(Self.action(.enter)) }
        #expect(await first.value == .fresh(.sent))
        #expect(await second.value == .answered)
        #expect(channel.calls == ["status", "write", "close"])
        // When the first could not type, the second failed as it did, and still did not try.
        let down = FakeChannel()
        down.records = nil
        let b = actions(down, clock: TestClock())
        let one = Task { @MainActor in await b.take(Self.action()) }
        let two = Task { @MainActor in await b.take(Self.action()) }
        #expect(await [one.value, two.value] == [.fresh(.unreachable), .fresh(.unreachable)])
        #expect(down.calls == ["status", "close"])
    }

    @Test func theSameTapAgainIsSaidToBeARepeat() async {
        let channel = FakeChannel()
        let a = actions(channel, clock: TestClock())
        let action = Self.action()
        #expect(await a.take(action) == .fresh(.sent))
        #expect(await a.take(action) == .repeated(.sent))
        #expect(await a.handle(action) == .sent)
        #expect(channel.written == ["\r"])
    }

    @Test func nothingIsTypedWhenTheWaitChanged() async {
        let changes: [JSONObject] = [
            ["id": "claude", "app": "claude", "state": "working"],
            ["id": "claude", "app": "claude", "state": "blocked", "kind": "permission", "msg": "Run it again?"],
            ["id": "claude", "app": "claude", "state": "blocked", "kind": "question", "msg": "Run it?"],
            ["id": "claude-2", "app": "claude", "state": "blocked", "kind": "permission", "msg": "Run it?"],
        ]
        for record in changes {
            let channel = FakeChannel()
            channel.records = [record.str("id") ?? "": ProgramStatus(record)]
            #expect(await actions(channel).handle(Self.action()) == .changed, "\(record)")
            #expect(channel.calls == ["status", "close"] && channel.written.isEmpty)
        }
        // The pane has no status at all any more.
        let gone = FakeChannel()
        gone.records = [:]
        #expect(await actions(gone).handle(Self.action()) == .changed)
        #expect(gone.written.isEmpty)
    }

    @Test func aHigherRecordThanTheOneTheWatchSawRefuses() async {
        // The pane's top record is what the snapshot named: another record that now ranks
        // above it (an error beside the wait is lower; a second wait with a lower id is not).
        let channel = FakeChannel()
        channel.records = ["claude": ProgramStatus(Self.waiting),
                           "aaa": ProgramStatus(["id": "aaa", "state": "blocked", "kind": "question", "msg": "Which?"])]
        #expect(await actions(channel).handle(Self.action()) == .changed)
        #expect(channel.written.isEmpty)
    }

    @Test func nothingIsTypedWhenTheStatusCannotBeRead() async {
        let channel = FakeChannel()
        channel.records = nil
        #expect(await actions(channel).handle(Self.action()) == .unreachable)
        #expect(channel.calls == ["status", "close"])
        let slow = FakeChannel()
        slow.silent = ["status"]
        #expect(await actions(slow).handle(Self.action()) == .unreachable)
        #expect(slow.written.isEmpty && slow.calls.last == "close")
    }

    @Test func eachWayAWriteEndsIsSaidAndNoneIsTriedAgain() async {
        for (delivery, result) in [(TerminalStream.Delivery.delivered, WatchActionResult.sent), (.unsent, .unreachable),
                                   (.refused, .changed), (.unknown, .unconfirmed)] {
            let channel = FakeChannel()
            channel.delivery = delivery
            #expect(await actions(channel).handle(Self.action()) == result, "\(delivery)")
            #expect(channel.calls.filter { $0 == "write" }.count == 1)
        }
        // A write whose answer never comes: not confirmed, and not sent again.
        let silent = FakeChannel()
        silent.silent = ["write"]
        #expect(await actions(silent).handle(Self.action()) == .unconfirmed)
        #expect(silent.calls == ["status", "write", "close"])
    }

    @Test func theSameTapTwiceIsTypedOnce() async {
        let channel = FakeChannel()
        let a = actions(channel)
        let tap = Self.action(id: "tap-1")
        #expect(await a.handle(tap) == .sent)
        #expect(await a.handle(tap) == .sent)
        #expect(channel.written.count == 1 && channel.calls.filter { $0 == "status" }.count == 1)
        // Arriving again while the first is still out: nothing more is typed, and nothing is claimed.
        let slow = FakeChannel()
        slow.silent = ["write"]
        let b = actions(slow)
        let again = Self.action(id: "tap-2")
        async let first = b.handle(again)
        await eventually { !slow.written.isEmpty }
        #expect(await b.handle(again) == .unconfirmed)
        _ = await first
        #expect(slow.written.count == 1)
    }

    @Test func itRemembersOnlyTheNewestTaps() async {
        let channel = FakeChannel()
        // Each tap long enough after the one before that the wait counts as a new one.
        let clock = TestClock()
        let a = actions(channel, clock: clock)
        for i in 0...GlanceActions.memory {
            _ = await a.handle(Self.action(id: "tap-\(i)"))
            clock.advance(60)
        }
        #expect(channel.written.count == GlanceActions.memory + 1)
        // The newest is still known.
        _ = await a.handle(Self.action(id: "tap-\(GlanceActions.memory)"))
        #expect(channel.written.count == GlanceActions.memory + 1)
    }

    @Test func bytesThatAreNoActionTypeNothing() async {
        let channel = FakeChannel()
        let a = actions(channel)
        #expect(await a.answer(Data("nonsense".utf8)) == .changed)
        #expect(channel.calls.isEmpty)
        let data = WatchActionWire.actionData(in: WatchActionWire.message(Self.action()))!
        #expect(await a.answer(data) == .sent)
    }

    @Test func aLaunchThatMustTypeNothingTypesNothing() async {
        let channel = FakeChannel()
        #expect(await actions(channel, enabled: false).handle(Self.action()) == .changed)
        #expect(channel.calls.isEmpty)
        // A server that is not one of the app's.
        #expect(await actions(nil).handle(Self.action()) == .changed)
    }

    @Test func aTestLaunchTypesOnlyIntoItsOwnSession() async {
        let other = FakeChannel()
        other.label = "work"
        #expect(await actions(other, only: "zz-test").handle(Self.action()) == .changed)
        #expect(other.calls == ["label", "close"])
        let own = FakeChannel()
        #expect(await actions(own, only: "zz-test").handle(Self.action()) == .sent)
        #expect(own.calls == ["label", "status", "write", "close"])
        let unread = FakeChannel()
        unread.label = nil
        #expect(await actions(unread, only: "zz-test").handle(Self.action()) == .unreachable)
        #expect(unread.written.isEmpty)
    }

    @Test func thePhoneAnswersBeforeTheWatchStopsWaiting() {
        let parts = GlanceActions.Parts()
        // A test launch's label read, the status read and the write, each at its limit.
        #expect(parts.readLimit * 2 + parts.answerLimit < WatchActionOutcome.replyLimit)
        #expect(parts.leaveLimit < parts.answerLimit)
    }

    @Test func theGuardReadsTheRecordTheSnapshotWriterPicks() {
        let statuses = ["claude": ProgramStatus(Self.waiting), "zsh": ProgramStatus(["id": "zsh", "state": "working"])]
        let current = GlanceActions.current(statuses)
        #expect(current == ActionGuard.Current(record: "claude", state: "blocked", kind: "permission", message: "Run it?"))
        #expect(current?.fingerprint == Self.fp)
        #expect(GlanceActions.current([:]) == nil)
        // The snapshot's own fingerprint is made from the same record.
        var meta = BlockMeta()
        meta.statuses = statuses
        #expect(GlanceSource.current(meta)?.fingerprint == Self.fp)
    }

    // MARK: The same words asked again

    /// The question everyone asks here, in the report of this time.
    static func asked(_ at: String) -> JSONObject {
        var r = waiting
        r["updated_at"] = at
        return r
    }

    /// The wait as the watch gets it: from the record, through the snapshot's own source.
    private func shown(_ record: JSONObject) -> WatchAction.Target {
        var meta = BlockMeta()
        meta.statuses = ["claude": ProgramStatus(record)]
        var target = Self.target
        target.at = GlanceSource.current(meta)?.at
        return target
    }

    @Test func anOldActionNeverAnswersTheSameWordsAskedAgain() async {
        // Answered at the computer after the snapshot was sent; then the agent asks the very
        // same words again.
        let channel = FakeChannel()
        channel.records = ["claude": ProgramStatus(Self.asked("2026-12-26T10:05:00.654321Z"))]
        let a = actions(channel)
        for kind in WatchAction.Kind.allCases {
            #expect(await a.take(Self.action(kind, target: shown(Self.asked("2026-12-26T10:00:00.123456Z")))) == .fresh(.changed))
        }
        #expect(channel.written.isEmpty)
        // The refusals hold nothing back: the question that stands is answered.
        #expect(await a.take(Self.action(target: shown(Self.asked("2026-12-26T10:05:00.654321Z")))) == .fresh(.sent))
        #expect(channel.written == ["\r"])
    }

    @Test func theComputersClockIsNeverComparedWithThePhones() async {
        // A computer years behind or ahead, and one that writes its own offset.
        for at in ["2001-01-01T00:00:00Z", "2099-01-01T00:00:00Z", "2026-12-06T03:41:07.5165894-05:00"] {
            let channel = FakeChannel()
            channel.records = ["claude": ProgramStatus(Self.asked(at))]
            #expect(await actions(channel).handle(Self.action(target: shown(Self.asked(at)))) == .sent, "\(at)")
        }
        // A clock set back: an earlier time is another report all the same.
        let channel = FakeChannel()
        channel.records = ["claude": ProgramStatus(Self.asked("2026-12-26T09:00:00Z"))]
        #expect(await actions(channel).handle(Self.action(target: shown(Self.asked("2026-12-26T10:00:00Z")))) == .changed)
        #expect(channel.written.isEmpty)
    }

    @Test func afterAnAnswerTheSameWordsAreHeldBackThenOnlyTheNewQuestionIsAnswered() async {
        let clock = TestClock()
        let channel = FakeChannel()
        channel.records = ["claude": ProgramStatus(Self.asked("1"))]
        let a = actions(channel, clock: clock)
        #expect(await a.take(Self.action(target: shown(Self.asked("1")))) == .fresh(.sent))
        // The status still reads as before the write: nothing more is typed.
        #expect(await a.take(Self.action(target: shown(Self.asked("1")))) == .answered)
        // Another report of the words, seconds after the key: the answered wait or a new one.
        channel.records = ["claude": ProgramStatus(Self.asked("2"))]
        clock.advance(5)
        #expect(await a.take(Self.action(target: shown(Self.asked("2")))) == .answered)
        clock.advance(GlanceActions.Parts().answeredFor)
        #expect(await a.take(Self.action(target: shown(Self.asked("1")))) == .fresh(.changed))
        #expect(await a.take(Self.action(target: shown(Self.asked("2")))) == .fresh(.sent))
        #expect(channel.written == ["\r", "\r"])
    }

    @Test func anOldActionUnderWayDoesNotTakeTheCurrentOneDownWithIt() async {
        let channel = FakeChannel()
        channel.records = ["claude": ProgramStatus(Self.asked("2"))]
        let a = actions(channel, clock: TestClock())
        let old = Task { @MainActor in await a.take(Self.action(target: shown(Self.asked("1")))) }
        let current = Task { @MainActor in await a.take(Self.action(target: shown(Self.asked("2")))) }
        let also = Task { @MainActor in await a.take(Self.action(target: shown(Self.asked("2")))) }
        #expect(await old.value == .fresh(.changed))
        // Of the two for the question that stands, one types.
        #expect(await [current.value, also.value].filter { $0 == .fresh(.sent) }.count == 1)
        #expect(channel.written == ["\r"])
    }

    @Test func anOlderWatchBeaconOrServerThatNamesNoReportStillWorks() async {
        // No report in the action: the words alone decide, as before.
        let channel = FakeChannel()
        channel.records = ["claude": ProgramStatus(Self.asked("2"))]
        #expect(await actions(channel).handle(Self.action()) == .sent)
        // A server that gives no time: the snapshot then names none either.
        #expect(shown(Self.waiting).at == nil)
        #expect(await actions(FakeChannel()).handle(Self.action(target: shown(Self.waiting))) == .sent)
        // An action that names a report the server no longer gives can't be told: nothing.
        let silent = FakeChannel()
        #expect(await actions(silent).handle(Self.action(target: shown(Self.asked("1")))) == .changed)
        #expect(silent.written.isEmpty)
    }

    // MARK: From an agent's row

    @Test func aRowsActionWorksWhereMessagesAreOffAndSharesTheirHold() async {
        // A launch that takes nothing from the watch still takes what the person taps in the app.
        let channel = FakeChannel()
        let a = actions(nil, enabled: false, clock: TestClock())
        #expect(await a.takeFromApp(Self.action(), working: false, through: channel) == .fresh(.sent))
        #expect(await a.handle(Self.action()) == .changed)
        // The wait was just answered from the row: the watch types nothing more, and the reverse.
        let shared = FakeChannel()
        let b = actions(shared, clock: TestClock())
        #expect(await b.takeFromApp(Self.action(), working: false, through: shared) == .fresh(.sent))
        #expect(await b.take(Self.action()) == .answered)
        #expect(shared.written == ["\r"])
    }

    @Test func aRowsInterruptStopsAWorkingAgentButNeverAQuestionThatCameMeanwhile() async {
        var target = Self.target
        target.fp = "working 0.1"
        for (state, app, result, written) in [("working", "claude", WatchActionResult.sent, ["\u{1b}"]), ("blocked", "claude", .changed, []),
                                              ("done", "claude", .changed, []), ("working", "opencode", .changed, []),
                                              ("working", "qwen-code", .changed, [])] {
            let channel = FakeChannel()
            channel.records = ["claude": ProgramStatus(["id": "claude", "app": app, "state": state, "msg": "Editing"])]
            let answer = await actions(nil).takeFromApp(Self.action(.interrupt, target: target), working: true, through: channel)
            #expect(answer == .fresh(result), "\(state) \(app)")
            #expect(channel.written == written, "\(state) \(app)")
        }
    }

    // MARK: Against a server

    /// A server whose one pane waits, with every request recorded.
    @MainActor
    final class World {
        let fake: FakeRexServer
        let address: String
        let model: AppModel
        let prefs: Prefs
        var started: [String] = []

        init(record: JSONObject = GlanceActionsTests.waiting) async throws {
            fake = try FakeRexServer(revision: RexControl.apiRevision, serverRevision: RexControl.apiRevision)
            address = try await fake.start()
            let name = "GlanceActionsTests-\(UUID().uuidString)"
            let d = UserDefaults(suiteName: name)!
            d.removePersistentDomain(forName: name)
            prefs = Prefs(defaults: d)
            prefs.servers = [ServerConfig(name: "Desk", url: address)]
            // As the app builds it: the servers are made and none is started.
            model = AppModel(prefs: prefs, connect: true)
            model.startServer = { [weak self] in self?.started.append($0.config.name) }
            fake.reply(GlanceActionsTests.status, ["records": [record]])
            fake.reply(GlanceActionsTests.write, [:])
            fake.reply("session.attach", ["view": [:] as JSONObject])
            fake.reply("session.list", ["sessions": [["session_id": "session:1", "label": "zz-test"] as JSONObject]])
        }

        var server: ServerConnection { model.servers[0] }

        /// The server's own connection is up, and its sync has begun and gets no further.
        func connect() async throws {
            fake.reply("session.bootstrap", .none)
            try await server.control.connect()
            #expect(await eventually { self.fake.count("session.bootstrap") == 1 })
            fake.forget()
        }

        func action(_ kind: WatchAction.Kind = .enter) -> WatchAction {
            var target = GlanceActionsTests.target
            target.server = server.id.uuidString
            return WatchAction(id: UUID().uuidString, kind: kind, target: target)
        }

        func actions(only: String? = nil) -> GlanceActions {
            // The limits are real time against a real connection. Long ones: these tests are
            // about what is asked of the server, and a busy machine answers late.
            var parts = GlanceActions.Parts()
            parts.readLimit = 60
            parts.leaveLimit = 60
            parts.answerLimit = 120
            parts.lookLimit = 60
            parts.replyLimit = 600
            let a = GlanceActions(parts: parts)
            a.enabled = { true }
            a.only = { only }
            a.channel = { [model] in model.actionChannel(to: $0, fromNotification: $1) }
            return a
        }

        var methods: [String] { fake.requests.map(\.method) }
        var writes: [JSONObject] { fake.calls(GlanceActionsTests.write) }
    }

    @Test func anActionThatWakesTheAppStartsNoServerAndTypesOnceOverOneShortConnection() async throws {
        let w = try await World()
        defer { w.fake.stop() }
        // A launch the system made in the background: no scene, so nothing may connect.
        for step in ScenePhases.steps(for: .background, initial: true) where step == .sceneVisible { w.model.sceneVisible() }
        #expect(!w.model.mayConnect)
        #expect(w.model.actionChannel(to: w.action().target) is OneShotActionChannel)
        let result = await w.actions().handle(w.action(.enter))
        #expect(result == .sent)
        // No server was started, and the server's own connection was never asked for anything.
        #expect(w.started.isEmpty && !w.model.mayConnect)
        #expect(w.server.phase == .idle && w.server.connectionSerial == 0 && w.server.control.state == .idle)
        // One connection, attached to the pane's session alone, which read the status and
        // typed once: no bootstrap, no session list, no events of the whole server, no pane opened.
        #expect(w.fake.helloCount == 1)
        #expect(w.methods == ["session.attach", Self.status, Self.write])
        #expect(w.fake.calls("session.attach").map { $0.str("session_id") } == ["session:1"])
        #expect(w.writes.count == 1)
        #expect(w.writes.first?.str("session_id") == "session:1" && w.writes.first?.str("block_id") == "block:1a")
        #expect(w.writes.first?.obj("args")?.str("data") == "\r")
        // Its label carries no device id, so no Beacon takes it for the app being open.
        let hello = try #require(w.fake.lastHello)
        let label = try #require(hello.obj("client")?.str("label") ?? hello.str("label"))
        #expect(!label.contains("#") && !label.contains(w.model.push.deviceID))
    }

    /// A computer that is there and never answers the write keeps the pane's keys back only so long.
    @Test func aWriteThatIsNeverAnsweredEndsSomeTimeAfterItsJob() async throws {
        let w = try await World()
        defer { w.fake.stop() }
        let activity = InputActivity()
        let channel = OneShotActionChannel(control: RexControl(address: w.address, client: ClientInfo(name: "t", version: "0", label: "t"))) { activity }
        channel.writeLimit = .milliseconds(50)
        w.fake.hold([Self.write])
        let write = Task { await channel.write("\r", session: "session:1", block: "block:1a", within: 60) { true } }
        #expect(await eventually { w.fake.count(Self.write) == 1 })
        #expect(activity.busy(in: "block:1a"))
        channel.close()
        #expect(activity.busy(in: "block:1a"), "it is still out")
        #expect(await write.value == .unknown)
        #expect(!activity.busy(in: "block:1a"))
    }

    @Test func anAppThatWasRestartedStillTellsTheReportsApart() async throws {
        // Nothing is remembered: the action and one read of the server decide.
        let w = try await World(record: Self.asked("2"))
        defer { w.fake.stop() }
        var old = w.action(), current = w.action()
        old.target.at = "1"
        current.target.at = "2"
        #expect(await w.actions().handle(old) == .changed)
        #expect(w.writes.isEmpty)
        #expect(await w.actions().handle(current) == .sent)
        #expect(w.writes.count == 1)
    }

    @Test func aWakeWhoseWaitChangedTypesNothing() async throws {
        let w = try await World(record: ["id": "claude", "app": "claude", "state": "working"])
        defer { w.fake.stop() }
        #expect(await w.actions().handle(w.action(.interrupt)) == .changed)
        #expect(w.methods == ["session.attach", Self.status])
        #expect(w.writes.isEmpty && w.started.isEmpty)
    }

    @Test func aWakeThatCannotReachTheComputerTypesNothingAndTriesOnce() async throws {
        let w = try await World()
        w.fake.stop()
        #expect(await w.actions().handle(w.action()) == .unreachable)
        #expect(w.started.isEmpty && w.writes.isEmpty)
    }

    @Test func aPaneThatIsGoneRefusesWithoutTyping() async throws {
        let w = try await World()
        defer { w.fake.stop() }
        w.fake.reply(Self.status, .error(code: "block_not_found", status: 404))
        #expect(await w.actions().handle(w.action()) == .changed)
        #expect(w.writes.isEmpty)
    }

    @Test func aSessionThatIsGoneRefusesWithoutTyping() async throws {
        let w = try await World()
        defer { w.fake.stop() }
        w.fake.reply("session.attach", .error(code: "session_not_found", status: 404))
        #expect(await w.actions().handle(w.action()) == .changed)
        #expect(w.methods == ["session.attach"] && w.writes.isEmpty)
    }

    @Test func aWriteTheServerRefusesIsNotSentAgain() async throws {
        let w = try await World()
        defer { w.fake.stop() }
        w.fake.reply(Self.write, .error(code: "block_not_found", status: 404))
        #expect(await w.actions().handle(w.action()) == .changed)
        #expect(w.fake.count(Self.write) == 1)
    }

    @Test func aTestLaunchOverAShortConnectionChecksTheSessionsLabelFirst() async throws {
        let w = try await World()
        defer { w.fake.stop() }
        #expect(await w.actions(only: "zz-other").handle(w.action()) == .changed)
        #expect(w.methods == ["session.list"] && w.writes.isEmpty)
        w.fake.forget()
        #expect(await w.actions(only: "zz-test").handle(w.action()) == .sent)
        #expect(w.methods == ["session.list", "session.attach", Self.status, Self.write])
    }

    /// The app is in front and its connection is so new that the server hasn't attached the pane's session to it: it
    /// tells nothing of it yet. Once it is attached the status is read again, and one Enter leaves.
    @Test func anEnterBeforeTheSessionIsAttachedReadsTheStatusOnceMoreAndTypesOnce() async throws {
        for attaches in [true, false] {
            let w = try await World()
            defer { w.fake.stop() }
            try await w.connect()
            defer { w.server.control.disconnect() }
            w.model.startServer = { _ in }
            w.model.sceneVisible()
            // `@unchecked`: read and written on the fake's queue alone.
            final class Access: @unchecked Sendable { var attached = false }
            let access = Access()
            w.fake.onRequest { r in
                if r.method == "session.attach", attaches { access.attached = true }
                return r.method == "session.attach" || access.attached ? nil : .error(code: "conflict", status: 409)
            }
            #expect(w.model.actionChannel(to: w.action().target) is LiveActionChannel)
            w.fake.forget()
            #expect(await w.actions().handle(w.action()) == (attaches ? .sent : .changed))
            #expect(w.methods == [Self.status, "session.attach", Self.status] + (attaches ? [Self.write] : []))
        }
    }

    @Test func inFrontTheServersOwnConnectionIsUsedAndAPaneOnScreenTypesThroughItsQueue() async throws {
        let w = try await World()
        defer { w.fake.stop() }
        try await w.connect()
        defer { w.server.control.disconnect() }
        // In front: a scene has shown and the app is not in the background.
        w.model.startServer = { _ in }
        w.model.sceneVisible()
        #expect(w.model.actionChannel(to: w.action().target) is LiveActionChannel)
        w.fake.forget()
        let hellos = w.fake.helloCount

        // A pane that is not on screen has no stream: one call on the same connection.
        #expect(await w.actions().handle(w.action(.enter)) == .sent)
        #expect(w.methods == [Self.status, Self.write] && w.fake.helloCount == hellos)

        // A pane on screen: the text goes through its stream's queue, behind what was typed.
        w.fake.forget()
        let stream = TerminalStream(control: w.server.control, sessionID: "session:1", blockID: "block:1a")
        stream.start()
        defer { stream.stop() }
        // This world serves no data socket, so the stream would stay behind its catch-up fence,
        // where nothing is typed. The pane here is one whose screen is current.
        stream.fence.reset()
        w.fake.delay(Self.write, seconds: 0.15)
        stream.send(text: "typed first")
        let result = await w.actions().handle(w.action(.interrupt))
        #expect(result == .sent)
        #expect(w.writes.compactMap { $0.obj("args")?.str("data") } == ["typed first", "\u{1b}"])
        #expect(w.fake.helloCount == hellos)

        // While it waits behind what was typed, that answers the question and the agent asks the
        // same words again: the phone has heard it, so the text never leaves.
        func hears(_ record: JSONObject) {
            w.server.handleBlockEvent(sessionID: "session:1", ["block_id": "block:1a", "name": "program_status_changed",
                                                               "payload": ["id": "claude", "record": record] as JSONObject])
        }
        for (then, answer) in [("2", WatchActionResult.changed), ("1", .sent)] {
            w.fake.reply(Self.status, ["records": [Self.asked("1")]])
            w.fake.forget()
            stream.send(text: "typed first")
            var queued = w.action(.enter)
            queued.target.at = "1"
            let channel = LiveActionChannel(w.server)
            #expect(await channel.statuses(session: "session:1", block: "block:1a")?["claude"]?.reportedAt == "1")
            let delivery = await channel.write("\r", session: "session:1", block: "block:1a", within: 60) {
                // Asked first as the write is called for: what comes next is heard after that.
                Task { @MainActor in hears(Self.asked(then)) }
                return true
            }
            #expect(delivery == (answer == .sent ? .delivered : .refused), "\(then)")
            #expect(w.writes.compactMap { $0.obj("args")?.str("data") } == (answer == .sent ? ["typed first", "\r"] : ["typed first"]))
        }

        // The same when the news comes between the read and the write, on screen or not.
        for onScreen in [true, false] {
            if !onScreen { stream.stop() }
            hears(Self.asked("1"))
            w.fake.reply(Self.status, ["records": [Self.asked("1")]])
            w.fake.forget()
            let channel = LiveActionChannel(w.server)
            _ = await channel.statuses(session: "session:1", block: "block:1a")
            hears(Self.asked("2"))
            #expect(await channel.write("\r", session: "session:1", block: "block:1a", within: 60) { true } == .refused)
            #expect(w.writes.isEmpty)
        }
        // The pane leaves the screen after the read with a message half sent: its text stands in the
        // line, and Enter would run it.
        w.fake.reply(Self.status, ["records": [Self.asked("2")]])
        w.fake.forget()
        w.fake.delay(Self.write, seconds: 1)
        stream.start()
        stream.fence.reset()
        stream.send(Array("message".utf8), thenAlone: [0x0d])
        let left = LiveActionChannel(w.server)
        #expect(await eventually { w.writes.count == 1 })
        _ = await left.statuses(session: "session:1", block: "block:1a")
        #expect(stream.hasPendingInput, "the Return waits for the text's answer")
        stream.park()
        #expect(await left.write("\r", session: "session:1", block: "block:1a", within: 60) { true } == .refused)
        stream.stop()
        w.fake.reply(Self.status, ["records": [Self.asked("1")]])
        w.fake.forget()
        // Records the app had not read yet, which go while the text waits: gone is news too.
        func leaves() {
            w.server.handleBlockEvent(sessionID: "session:1", ["block_id": "block:1a", "name": "program_status_removed",
                                                               "payload": ["ids": ["claude"]] as JSONObject])
        }
        leaves()
        let unread = LiveActionChannel(w.server)
        #expect(await unread.statuses(session: "session:1", block: "block:1a")?["claude"]?.reportedAt == "1")
        leaves()
        #expect(await unread.write("\r", session: "session:1", block: "block:1a", within: 60) { true } == .refused)
        #expect(w.writes.isEmpty)

        // In the background the same server is not trusted to be up: a short connection.
        w.model.enteredBackground()
        #expect(w.model.actionChannel(to: w.action().target) is OneShotActionChannel)
    }

    @Test func anActionForAServerTheAppDoesNotHaveHasNoChannel() async throws {
        let w = try await World()
        defer { w.fake.stop() }
        var action = w.action()
        action.target.server = UUID().uuidString
        #expect(w.model.actionChannel(to: action.target) == nil)
        #expect(await w.actions().handle(action) == .changed)
        #expect(w.methods.isEmpty)
    }

    /// A notification came from its computer, whatever the app thinks of that computer since before the phone
    /// slept. So its tap gets one attempt, which leaves the breaker and the timer as they were. The watch's doesn't.
    @Test(arguments: [true, false]) func aTapOnANotificationTriesAComputerGivenUpOnOnce(dormant: Bool) async throws {
        let w = try await World()
        defer { w.fake.stop() }
        let control = w.server.control, other = w.model.makeControl(w.server.config, client: w.model.previewClient, governor: w.model.reconnect)
        for c in dormant ? [control] : [control, other] {
            c.dropForTesting(unreachable: true)
            for _ in 0..<(dormant ? w.model.reconnect.policy.dormantAfter : 1) { try? await c.connect() }
        }
        defer { for c in [control, other] { c.disconnect() } }
        func givenUp() -> Bool { control.dormant == dormant && w.model.reconnect.breakerOpen == !dormant }
        #expect(givenUp() && w.fake.helloCount == 0)

        #expect(await w.actions().handle(w.action()) == .unreachable)
        #expect(w.fake.helloCount == 0 && w.writes.isEmpty)
        #expect(await w.actions().take(w.action(), fromNotification: true) == .fresh(.sent))
        #expect(w.fake.helloCount == 1 && w.writes.count == 1)
        // As the app's delegate hands it over.
        w.model.actions.enabled = { true }
        w.model.actions.channel = { [model = w.model] in model.actionChannel(to: $0, fromNotification: $1) }
        AppDelegate.launching(with: w.model)
        let delegate = AppDelegate()
        delegate.takeLaunchModel()
        await delegate.actions.handle(PushActionResponse(action: "ENTER", request: "zz-dormant", delivered: Date(), info: [
            "server": w.address, "session_id": Self.target.session, "block_id": Self.target.block, "record": Self.target.record, "fp": Self.target.fp]))
        #expect(w.fake.helloCount == 2 && givenUp())
        // Deny and Allow Once ask over one connection too. This phone's Beacon isn't there to answer.
        let ask = PushAction.Ask(id: AgentChoiceTests.id, computer: w.server.id.uuidString, session: "session:1", block: "block:1a")
        #expect(await w.model.answerChoice(ask, .allow, shown: "", mayLeave: { true }) == .unreached)
        #expect(w.fake.helloCount == 3 && givenUp())

        // One that fails is not made again, and changes nothing.
        let short = w.model.shortHelper(w.server)
        var attempts = 0
        short.control.onAttempt = { _ in attempts += 1 }
        short.control.dropForTesting(unreachable: true)
        #expect(await !short.connect())
        #expect(attempts == 1 && !short.control.isWanted && short.control.state == .idle && givenUp())
    }

    // MARK: Require Face ID

    /// A tap from a watch or a notification that was there before the setting types nothing,
    /// also when the setting goes on while the pane is read.
    @Test func withRequireFaceIDOnNothingIsTyped() async {
        let channel = FakeChannel()
        let a = actions(channel)
        a.refuses = { true }
        #expect(await a.handle(Self.action(.enter)) == .changed)
        #expect(channel.calls.isEmpty)
        let late = FakeChannel()
        let b = actions(late)
        b.refuses = { late.calls.contains("status") }
        #expect(await b.handle(Self.action(.enter)) == .changed)
        #expect(late.written.isEmpty)
        // Or while the text waits for its turn: that is asked as the last thing.
        let last = FakeChannel()
        let c = actions(last)
        var on = false
        c.refuses = { on }
        last.beforeWrite = { on = true }
        #expect(await c.handle(Self.action(.enter)) != .sent)
        #expect(last.written.isEmpty)
    }
}
