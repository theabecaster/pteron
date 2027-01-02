import XCTest
@testable import RexKit

/// A pane that is loaded before anybody has looked at it (`TerminalStream.startUnseen`): it says nothing to its
/// program, counts for nobody as a pane on screen, and where it ends it stays so.
@MainActor
final class StreamUnseenTests: XCTestCase {
    private var control: RexControl!
    private var link: FakeLink!
    private var streams: [TerminalStream] = []
    private var ended = 0

    override func setUp() async throws {
        control = RexControl(address: "http://127.0.0.1:9", client: ClientInfo(name: "test", version: "0", label: "test"))
        link = FakeLink()
        ended = 0
    }

    override func tearDown() async throws {
        for s in streams { s.stop() }
        streams = []
    }

    private func stream(_ block: String = "block:ahead") -> TerminalStream {
        let s = TerminalStream(control: control, link: link, sessionID: "session:test", blockID: block)
        let sink = StreamSnapshotHandoffTests.Sink()
        s.sink = sink
        sinks.append(sink)
        log = SleepLog()
        log.attach(to: s)
        s.onUnseenEnded = { [weak self] in self?.ended += 1 }
        streams.append(s)
        return s
    }
    private var sinks: [StreamSnapshotHandoffTests.Sink] = []
    /// The waits of the stream that was made last.
    private var log: SleepLog!

    /// One that was loaded and is live, with its whole history.
    private func loaded() async -> TerminalStream {
        let s = stream()
        s.startUnseen()
        let asked = await eventually { self.link.sockets.last?.isHello == true }
        XCTAssertTrue(asked)
        link.sockets.last?.push(Wire.opening)
        let down = await eventually { s.isLive && !s.loadsHistory && !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        return s
    }

    private func asked(_ method: String) -> Int { link.count(method) }

    /// Nothing that the stream does by itself under a person's eyes follows, however long one waits.
    private func staysEnded(_ s: TerminalStream, sockets: Int, tickets: Int = 1, line: UInt = #line) async {
        let told = await eventually { self.ended == 1 }
        XCTAssertTrue(told, line: line)
        await settle()
        XCTAssertEqual(link.sockets.count, sockets, "no socket of its own", line: line)
        XCTAssertEqual(asked("data.connect"), tickets, "and no ticket", line: line)
        XCTAssertEqual(asked("com.superlogical.terminal.format"), 0, "and no screen read", line: line)
        XCTAssertFalse(s.isLive, line: line)
        XCTAssertEqual(ended, 1, "said once", line: line)
    }

    // MARK: Nobody's pane yet

    func testAnUnseenStreamIsNoPaneOfAnybody() async {
        let s = await loaded()
        XCTAssertNil(control.stream(block: s.blockID))
        XCTAssertFalse(s.isCurrent, "nobody sees what it shows")
        var ran = false
        s.whenCurrent { ran = true }
        await settle()
        XCTAssertFalse(ran)
        s.firstShown()
        XCTAssertTrue(control.stream(block: s.blockID) === s)
    }

    func testNothingLeavesForTheProgramOfAnUnseenPane() async {
        let s = await loaded()
        s.send(text: "a")
        s.send(report: Array("\u{1b}[I".utf8))
        s.send(report: Array("\u{1b}[<0;1;1M".utf8))
        s.sendOnce(text: "b") { XCTAssertEqual($0, .unsent) }
        s.perform(action: "pane.clear", args: nil) { _ in }
        s.forward(key: ["key": "a"])
        await settle()
        XCTAssertEqual(link.methods, ["data.connect"])
    }

    /// Refused as it comes: a stream that kept it would send it once somebody looks at the pane.
    func testWhatIsTypedUnseenIsNeitherCountedNorQueued() async {
        let s = await loaded()
        var dropped = 0, ends: [TerminalStream.Delivery] = []
        s.onInputDropped = { dropped += 1 }
        XCTAssertFalse(s.send(text: "a"))
        XCTAssertFalse(s.send(Array("b".utf8), thenAlone: [0x0d], ended: { ends.append($0) }))
        XCTAssertFalse(s.send(text: "\u{3}"))
        XCTAssertEqual(dropped, 3)
        XCTAssertEqual(ends, [.unsent])
        XCTAssertEqual(control.inputActivity.typed(in: s.blockID), 0)
        XCTAssertFalse(control.inputActivity.busy)
    }

    /// The fence of a program that never pauses lets Ctrl-C past once it is a second old.
    func testCtrlCDoesNotPassTheFenceOfAnUnseenPane() async {
        let s = await loaded()
        link.sockets[0].pingPlan = .held
        let start = ContinuousClock.now
        s.now = { start }
        log.held = [s.wakeTimeout]
        s.wake()
        link.sockets[0].push(Array("busy\r\n".utf8))
        await settle()
        XCTAssertTrue(s.isFenced && s.isLive)
        s.now = { start + .seconds(5) }
        s.send(text: "\u{3}")
        await settle()
        XCTAssertEqual(link.written, [])
    }

    // MARK: It repairs nothing by itself

    func testADroppedSocketIsNotReplacedAndItsPlaceIsKept() async {
        let s = await loaded()
        link.sockets[0].drop()
        await staysEnded(s, sockets: 1)
        XCTAssertTrue(s.canGoOn)
        s.firstShown()
        s.unpark()
        let resumed = await eventually { self.link.sockets.count == 2 && self.link.sockets[1].isResume }
        XCTAssertTrue(resumed, "it goes on once it is opened")
    }

    func testAClosedPaneIsOverAtOnce() async {
        let s = await loaded()
        s.closesMayBeMoves = { true }
        link.sockets[0].drop(code: 4000)
        await staysEnded(s, sockets: 1)
        XCTAssertFalse(s.canGoOn)
    }

    /// The person comes in the turn in which it closed, or later.
    func testAClosedPaneThatIsOpenedIsNotDialled() async {
        for later in [false, true] {
            link = FakeLink()
            ended = 0
            let s = await loaded()
            link.sockets[0].drop(code: 4000)
            if later { await settle() }
            s.firstShown()
            s.unpark()
            await settle()
            XCTAssertEqual(link.sockets.count, 1, "later: \(later)")
            XCTAssertEqual(asked("data.connect"), 1, "later: \(later)")
        }
    }

    func testAFailedStartIsNotTriedAgain() async {
        for refusal in ["conflict", "not_found"] {
            link = FakeLink()
            ended = 0
            link.failures["data.connect"] = [RexError(code: refusal, message: "no", status: 409)]
            let s = stream()
            s.startUnseen()
            let told = await eventually { self.ended == 1 }
            XCTAssertTrue(told, refusal)
            await settle()
            XCTAssertEqual(asked("data.connect"), 1, refusal)
            XCTAssertTrue(link.sockets.allSatisfy { $0.closed || $0.aborted }, refusal)
        }
    }

    /// The server still has the old socket. A pane on screen asks again for a moment (`busyRetryLimit`).
    func testABusyTerminalIsNotAskedAgain() async {
        link.plans = Array(repeating: .reject(TerminalStream.busyReason), count: 10)
        let s = stream()
        s.startUnseen()
        await staysEnded(s, sockets: 1)
    }

    /// Only the control connection is lost, with an answer: the data socket is as alive as before.
    func testTheEndOfTheControlConnectionEndsItBeforeTheNextOneIsTried() async {
        let sockets = FakeControlSockets()
        control = RexControl(address: "https://desk.example.ts.net", client: ClientInfo(name: "test", version: "0", label: "test"),
                             clock: FakeControlClock(), transport: sockets)
        let connecting = Task { [control] in try? await control!.connect() }
        let asked = await eventually { sockets.count == 1 && sockets.last.isWaitingToReceive }
        XCTAssertTrue(asked)
        sockets.last.welcome()
        await connecting.value
        let s = await loaded()
        let pings = link.sockets[0].pings
        sockets.last.closeCode = .goingAway
        sockets.last.failReceive()
        let dropped = await eventually { self.control.state != .connected }
        XCTAssertTrue(dropped)
        XCTAssertFalse(s.isLive, "in the turn of the loss")
        XCTAssertEqual(sockets.count, 1, "no other attempt was made yet")
        link.connect()
        await staysEnded(s, sockets: 1)
        XCTAssertEqual(link.sockets[0].pings, pings)
        XCTAssertTrue(s.canGoOn)
        control.disconnect()
    }

    func testWithoutAConnectionItDoesNotWaitForOne() async {
        link.disconnect()
        let s = stream()
        s.startUnseen()
        let told = await eventually { self.ended == 1 }
        XCTAssertTrue(told)
        link.connect()
        await settle()
        XCTAssertEqual(link.sockets.count, 0)
        XCTAssertEqual(asked("data.connect"), 0)
    }

    func testAnotherClientOnTheServerEndsItAndStartsNothing() async {
        let s = await loaded()
        link.disconnect()
        link.clientGeneration += 1
        link.connect()
        await staysEnded(s, sockets: 1)
        XCTAssertFalse(s.canGoOn)
    }

    func testASnapshotThatCannotBeRestoredIsNotReadAsText() async {
        let s = await loaded()
        s.snapshotRestoreFailed(of: s.snapshotSerial)
        await staysEnded(s, sockets: 1)
    }

    /// Its stream could go on, but over a screen that isn't there.
    func testASnapshotThatCannotBeRestoredComesAnewWhenThePaneIsOpened() async {
        let s = await loaded()
        s.snapshotRestoreFailed(of: s.snapshotSerial)
        s.firstShown()
        s.unpark()
        let again = await eventually { self.link.sockets.count == 2 && self.link.sockets[1].sent.isEmpty == false }
        XCTAssertTrue(again)
        XCTAssertTrue(link.sockets.last?.isHello == true, "no RESUME")
    }

    func testAMoveToAnotherSessionEndsIt() async {
        let s = await loaded()
        s.expectMove()
        s.moved(to: "session:other")
        await staysEnded(s, sockets: 1)
        XCTAssertFalse(s.canGoOn)
    }

    /// The person comes in the turn the stream ended, before that is told: then it is a parked pane like any other.
    func testAnEndThatThePersonComesBeforeIsNotTold() async {
        let s = await loaded()
        s.moved(to: "session:other")
        XCTAssertTrue(s.isParked)
        s.firstShown()
        await settle()
        XCTAssertEqual(ended, 0)
        s.unpark()
        let again = await eventually { self.link.sockets.count == 2 && s.isLive }
        XCTAssertTrue(again)
        await settle()
        XCTAssertEqual(ended, 0)
    }

    // MARK: A write that went past it

    /// The watch answers a pane that is only loaded, and the person opens it before that answer is in.
    func testAKeyWaitsForTheWriteThatWentPastTheStream() async {
        let s = await loaded()
        var answer: CheckedContinuation<Void, Never>?
        let past = Task { [control] in
            await control!.inputActivity.writePast(s.blockID) { await withCheckedContinuation { answer = $0 } }
        }
        let out = await eventually { answer != nil }
        XCTAssertTrue(out)
        s.firstShown()
        let current = await eventually { s.isCurrent }
        XCTAssertTrue(current)
        s.send(text: "y")
        s.send(text: "\r")
        await settle()
        XCTAssertEqual(link.written, [], "Rex orders no two writes that are out together")
        answer?.resume()
        await past.value
        let went = await eventually { self.link.written == ["y\r"] }
        XCTAssertTrue(went)
    }

    /// A reply looks at the pane only once nothing is on its way there, and a long read goes on only then.
    func testAWriteThatWentPastTheStreamIsInputOnItsWay() async {
        let activity = InputActivity()
        var answer: CheckedContinuation<Void, Never>?
        let past = Task { await activity.writePast("block:1") { await withCheckedContinuation { answer = $0 } } }
        let out = await eventually { answer != nil }
        XCTAssertTrue(out)
        XCTAssertTrue(activity.busy && activity.busy(in: "block:1") && !activity.busy(in: "another"))
        var settled = false
        let waiter = Task {
            await activity.settle("block:1", within: .seconds(60))
            settled = true
        }
        await settle()
        XCTAssertFalse(settled)
        answer?.resume()
        await past.value
        await waiter.value
        XCTAssertFalse(activity.busy || activity.busy(in: "block:1"))
    }
}
