import XCTest
@testable import RexKit

/// When what the person sees is current, and what becomes of what is typed while it isn't: one batch,
/// which goes whole over the screen it was typed at, or ends whole with one notice.
@MainActor
final class StreamCurrentTests: XCTestCase {
    typealias Sink = StreamFenceTests.Sink
    private static let write = "com.superlogical.terminal.write"
    private static let press = "\u{1b}[99;5u", release = "\u{1b}[99;5:3u"
    private static let deadline = Duration.seconds(ReconnectPolicy.standard.connectDeadline)

    private var notices: [TerminalStream.Notice] = []
    private var streams: [TerminalStream] = []
    private var logs: [SleepLog] = []

    override func tearDown() async throws {
        for s in streams { s.stop() }
        for log in logs {
            for d in log.held { log.release(d) }
        }
        logs = []
        streams = []
    }

    /// A live stream with a current screen. Its pongs and every wait of a second or more pass only when
    /// the test says so.
    private func current(_ link: FakeLink) async -> (TerminalStream, Sink, SleepLog) {
        let sink = Sink()
        let (s, log) = makeStream(link: link, sink: sink)
        log.held = [.seconds(1), s.wakeTimeout, s.wakeGrace, Self.deadline, Self.deadline * 2]
        logs.append(log)
        streams.append(s)
        s.onActionFailed = { [weak self] in self?.notices.append($0) }
        s.start()
        await catchUp(s, link)
        link.sockets[0].pingPlan = .held
        link.onOpen = { $0.pingPlan = .held }
        return (s, sink, log)
    }

    private func pass(_ time: Duration, _ s: TerminalStream) {
        let now = s.now() + time
        s.now = { now }
    }

    private func isDown(_ s: TerminalStream) async -> Bool { await eventually { !s.isFenced } }

    /// The control connection is lost and comes back with the same client.
    private func reconnect(_ link: FakeLink) async {
        link.disconnect()
        link.connect()
        await settle()
    }

    // MARK: Bytes that are here and not on the screen

    /// The program's question was received as the key was typed, and not drawn yet.
    func testAKeyTypedOverAScreenThatIsNotParsedYetIsDropped() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        sink.parsesLate = true
        link.sockets[0].push([0x3f])
        await settle()
        link.disconnect()
        s.send(text: "\r")
        sink.parsesLate = false
        sink.finishParsing()
        link.connect()
        await settle()
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [.paneChanged])
    }

    /// The answer came behind a question that is still to be parsed, and nothing waited for it.
    func testTheAnswerCountsOnceWhatCameBeforeItIsParsed() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        let fences = sink.fence.count
        await reconnect(link)
        sink.parsesLate = true
        link.sockets[0].push([0x3f])
        await settle()
        link.sockets[0].pong()
        await settle()
        XCTAssertEqual(sink.fence.count, fences, "nobody typed")
        s.send(text: "\r")
        await settle()
        XCTAssertEqual(link.written, [])
        sink.parsesLate = false
        sink.finishParsing()
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [.paneChanged])
        s.send(text: "y")
        let sent = await eventually { link.written == ["y"] }
        XCTAssertTrue(sent, "at the screen the person sees now")
    }

    /// Whoever waits for a current screen raises no fence, whatever came.
    func testAWaiterRaisesNothing() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        let fences = sink.fence.count
        await reconnect(link)
        var ran = 0
        s.whenCurrent { ran += 1 }
        link.sockets[0].push([0x61])
        await settle()
        XCTAssertEqual(ran, 0)
        link.sockets[0].pong()
        let done = await eventually { ran == 1 }
        XCTAssertTrue(done)
        XCTAssertEqual(sink.fence.count, fences)
    }

    // MARK: How long it waits

    /// One deadline, from the first key: a second loss, a key that never left and what is typed later
    /// don't renew it. All of it ends with one notice, a message unsent.
    func testWhatIsTypedOfflineEndsAtTheFirstKeysDeadline() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        var ended: [TerminalStream.Delivery] = []
        link.disconnect()
        s.send(text: "a")
        s.send(Array("b".utf8), thenAlone: [0x0d], ended: { ended.append($0) })
        await settle()
        await reconnect(link)
        s.send(text: "c")
        XCTAssertEqual(notices, [])
        log.release(Self.deadline)
        let told = await eventually { !self.notices.isEmpty }
        XCTAssertTrue(told)
        XCTAssertEqual(notices, [.stillReconnecting])
        XCTAssertEqual(ended, [.unsent])
        s.send(text: "d")
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [.stillReconnecting], "one notice for all of it")
    }

    /// The screen keeps still for a second. After that the person sees what came, and what was typed goes
    /// then and not at the end of the wait.
    func testWhatWasTypedEndsAsItsScreenVisiblyChanges() async {
        for cameBefore in [true, false] {
            notices = []
            let link = FakeLink()
            let (s, _, log) = await current(link)
            link.disconnect()
            s.send(text: "\r")
            await settle()
            if cameBefore { link.sockets[0].push([0x3f]) }
            await settle()
            XCTAssertEqual(notices, [], "nobody sees it yet")
            log.release(.seconds(1))
            await settle()
            if !cameBefore {
                XCTAssertEqual(notices, [])
                link.sockets[0].push([0x3f])
                await settle()
            }
            XCTAssertEqual(notices, [.paneChanged], "came before the second was over: \(cameBefore)")
        }
    }

    /// A program that only draws the same screen again takes nothing away.
    func testARedrawOfTheSameScreenEndsNothing() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        sink.screenItHeld = true
        link.disconnect()
        s.send(text: "x")
        await settle()
        log.release(.seconds(1))
        link.sockets[0].push([0x61])
        await settle()
        XCTAssertEqual(notices, [])
        link.connect()
        await settle()
        link.sockets[0].pong()
        let sent = await eventually { link.written == ["x"] }
        XCTAssertTrue(sent)
    }

    // MARK: One check

    /// The socket had answered, and the fence only waited for quiet. Then the connection was lost.
    func testANewQuestionWithdrawsTheAnswerToTheLastOne() async {
        for typed in [true, false] {
            let link = FakeLink()
            let (s, sink, log) = await current(link)
            log.held.formUnion([s.fence.timing.quiet, s.fence.timing.cap])
            let fences = sink.fence.count
            s.wake()
            await settle()
            link.sockets[0].pong()
            await settle()
            var ran = 0
            s.whenCurrent { ran += 1 }
            if typed { s.send(text: "x") }
            await reconnect(link)
            log.release(s.fence.timing.quiet)
            log.release(s.fence.timing.cap)
            await settle()
            XCTAssertEqual(sink.fence.count, fences + 1, "typed: \(typed)")
            XCTAssertEqual(ran, 0)
            XCTAssertEqual(link.written, [])
            link.sockets[0].pong()
            await settle()
            log.release(s.fence.timing.quiet)
            let done = await eventually { link.written == (typed ? ["x"] : []) && ran == 1 }
            XCTAssertTrue(done)
        }
    }

    /// A return's patience is short. A connection that was lost after it says nothing about the socket.
    func testAReconnectDoesNotInheritTheReturnsPatience() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.wake()
        await settle()
        await reconnect(link)
        log.release(s.wakeTimeout)
        await settle()
        XCTAssertFalse(link.sockets[0].aborted)
    }

    /// The control connection is gone as the check looks for a sign of life: the check goes on, and ends.
    func testACheckEndsWithoutAConnectionToAsk() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        await reconnect(link)
        link.disconnect()
        for _ in 0..<3 {
            log.release(Self.deadline)
            log.release(Self.deadline * 2)
            await settle()
        }
        XCTAssertTrue(link.sockets[0].aborted)
        XCTAssertTrue(s.isFenced)
    }

    /// A check was open as the app left for longer than any check lasts. Its socket works, and has the
    /// return's whole patience, in the order in which the app comes back.
    func testAReturnBeginsANewCheck() async {
        for hostFirst in [true, false] {
            let link = FakeLink()
            let (s, _, log) = await current(link)
            await reconnect(link)
            s.control.enteredBackground()
            pass(.seconds(90), s)
            if hostFirst { s.wake() }
            s.control.wake()
            link.connect()
            if !hostFirst { s.wake() }
            await settle()
            XCTAssertFalse(link.sockets[0].aborted, "host first: \(hostFirst)")
            XCTAssertTrue(s.isFenced)
            // The first of them is from before the app left.
            while link.sockets[0].waitingPings > 0 { link.sockets[0].pong() }
            let down = await isDown(s)
            XCTAssertTrue(down)
            XCTAssertFalse(link.sockets[0].aborted)
            log.release(s.wakeTimeout)
            log.release(s.wakeGrace)
            await settle()
            XCTAssertFalse(link.sockets[0].aborted)
        }
    }

    /// The same with a socket that is dead: a pane that nobody looks at finds that out as soon.
    func testAReturnFindsADeadSocketSoonAlsoWhereNobodyLooks() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        await reconnect(link)
        s.control.enteredBackground()
        s.control.wake()
        link.connect()
        await settle()
        log.release(s.wakeTimeout)
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped)
    }

    // MARK: Messages

    /// A message sent while the socket has yet to answer raises the fence by itself. That makes its own
    /// stamp no older.
    func testAMessagesOwnFenceDoesNotMakeItsStampOld() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        await reconnect(link)
        let stamp = s.inputStamp
        var ended: [TerminalStream.Delivery] = []
        s.send(Array("hello".utf8), thenAlone: [0x0d], still: { s.inputStamp.isSameBehindFence(as: stamp) }, ended: { ended.append($0) })
        XCTAssertTrue(s.isFenced)
        link.sockets[0].pong()
        let done = await eventually { !ended.isEmpty }
        XCTAssertTrue(done)
        XCTAssertEqual(ended, [.delivered])
        XCTAssertEqual(link.written, ["hello", "\r"])
    }

    // MARK: Actions

    /// What acts on the screen as it is now is refused while the connection is away, and what was typed
    /// before it ends with it, whatever came first. One notice for all of it.
    func testAnActionMadeOfflineIsRefusedWithWhatWasTypedBeforeIt() async {
        for typedFirst in [true, false] {
            notices = []
            let link = FakeLink()
            let (s, _, _) = await current(link)
            link.disconnect()
            var ran: [Bool] = []
            if typedFirst { s.send(text: "x") }
            s.perform(action: "dev_layout", args: nil, ended: { ran.append($0) }) { _ in }
            s.forward(key: ["key": "a"])
            XCTAssertFalse(s.send(report: Array("\u{1b}[<0;1;1M".utf8)))
            if !typedFirst { s.send(text: "x") }
            XCTAssertEqual(ran, [false])
            XCTAssertEqual(notices, [.stillReconnecting], "typed first: \(typedFirst)")
            link.connect()
            await settle()
            link.sockets[0].pong()
            let down = await isDown(s)
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.inputTrace, [])
            s.send(text: "y")
            let sent = await eventually { link.written == ["y"] }
            XCTAssertTrue(sent)
        }
    }

    // MARK: Ctrl-C

    /// Comes back to a pane that writes and writes.
    private func flooded(_ link: FakeLink) async -> TerminalStream {
        let (s, _, _) = await current(link)
        s.wake()
        link.sockets[0].push([0x61])
        await settle()
        pass(.milliseconds(1100), s)
        return s
    }

    /// Two pieces that read as Ctrl-C only once they are joined are no Ctrl-C.
    func testCtrlCIsWhatWasTypedAsOne() async {
        let link = FakeLink()
        let s = await flooded(link)
        s.send(text: "\u{1b}[99;5")
        s.send(text: "u")
        s.send(text: "\u{3}")
        await settle()
        XCTAssertEqual(link.written, ["\u{3}"])
        XCTAssertEqual(notices, [.paneChanged])
    }

    /// A message has begun to leave as Ctrl-C cuts it. Its answer takes the rest of it along, not the Ctrl-C.
    func testCtrlCOutlivesTheMessageItCuts() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.held = [Self.write]
        var ended: [TerminalStream.Delivery] = []
        s.send(Array("hello".utf8), thenAlone: [0x0d], ended: { ended.append($0) })
        s.wake()
        link.sockets[0].push([0x61])
        await settle()
        pass(.seconds(2), s)
        s.send(text: "\u{3}")
        link.held = []
        link.release()
        let sent = await eventually { link.written == ["hello", "\u{3}"] }
        XCTAssertTrue(sent, "\(link.written)")
        XCTAssertEqual(ended, [.partial])
    }

    /// What became of a press counts for the one release that follows it, and not behind a later fence.
    func testAPressDecidesForItsOwnReleaseOnly() async {
        let link = FakeLink()
        let s = await flooded(link)
        s.send(text: Self.press)
        await settle()
        while link.sockets[0].waitingPings > 0 {
            link.sockets[0].pong()
            await settle()
        }
        let down = await isDown(s)
        XCTAssertTrue(down)
        s.wake()
        s.send(text: Self.release)
        await settle()
        XCTAssertEqual(link.written, [Self.press], "it waits like any key")
        while link.sockets[0].waitingPings > 0 {
            link.sockets[0].pong()
            await settle()
        }
        let sent = await eventually { link.written == [Self.press, Self.release] }
        XCTAssertTrue(sent)
    }

    func testADroppedPressTakesOneReleaseAlong() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.disconnect()
        s.send(text: Self.press)
        link.sockets[0].push([0x3f])
        link.connect()
        await settle()
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        s.send(text: Self.release)
        await settle()
        XCTAssertEqual(link.written, [])
        s.send(text: Self.release)
        let sent = await eventually { link.written == [Self.release] }
        XCTAssertTrue(sent)
    }
}
