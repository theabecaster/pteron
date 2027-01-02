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

    /// A return's patience is short, and a control connection that was lost after it and is back gives the socket no
    /// more of it.
    func testAReconnectLeavesTheReturnsCheckAsItIs() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.wake()
        await settle()
        await reconnect(link)
        XCTAssertFalse(link.sockets[0].aborted)
        log.release(s.wakeTimeout)
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped)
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

    /// It had its turn past the fence. The next boundary takes its permission, wherever it is by then.
    func testACtrlCThatHadItsTurnIsStoppedByTheNextBoundary() async {
        for boundary in ["wake", "restart", "client"] {
            notices = []
            let link = FakeLink()
            let (s, sink, _) = await current(link)
            s.wake()
            link.sockets[0].push([0x61])
            await settle()
            pass(.milliseconds(1100), s)
            sink.screenItHeld = true
            link.startsNow = false
            s.send(text: Self.press)
            switch boundary {
            case "wake": s.wake()
            case "restart": s.restart()
            default:
                link.clientGeneration += 1
                link.disconnect()
                link.connect()
            }
            await settle()
            XCTAssertEqual(link.written, [], boundary)
            XCTAssertEqual(notices.count, 1, boundary)
            s.send(text: Self.release)
            if boundary != "wake" { link.sockets[1].push(Wire.opening) }
            let back = await eventually {
                while link.sockets.last!.waitingPings > 0 { link.sockets.last!.pong() }
                return s.isCurrent
            }
            XCTAssertTrue(back, boundary)
            await settle()
            XCTAssertEqual(link.written, [], "\(boundary): nor does its release go")
        }
    }

    /// The press is dropped with an action that was refused, and the key let go only after the reconnect.
    func testAReleaseBehindALaterBoundaryStillGoesWithItsDroppedPress() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.disconnect()
        s.send(text: Self.press)
        s.perform(action: "pane.clear", args: nil, origin: .palette, title: "Clear") { _ in }
        link.connect()
        await settle()
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        s.send(text: Self.release)
        await settle()
        XCTAssertEqual(link.written, [])
        s.send(text: Self.press)
        s.send(text: Self.release)
        let sent = await eventually { link.written.joined() == Self.press + Self.release }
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

    // MARK: The one gate

    private enum Went: CaseIterable { case key, action, once, report, text }

    /// What had its turn, and not left yet, as the stream learned that its screen is behind. It doesn't go,
    /// whatever it is, and doesn't wait for a screen either.
    func testNothingLeavesOnceTheScreenMayBeBehind() async {
        for went in Went.allCases {
            for behind in ["wake", "drop", "frame", "reconnect"] {
                notices = []
                let what = "\(went), \(behind)"
                let link = FakeLink()
                let (s, _, _) = await current(link)
                // As on a link that can't take a request in the caller's turn.
                link.startsNow = false
                var ended: [TerminalStream.Delivery] = [], ran: [Bool] = [], left = 0
                switch went {
                case .key: s.forward(key: ["key": "F5"])
                case .action: s.perform(action: "dev_layout", args: nil, ended: { ran.append($0) }) { _ in }
                case .once: s.sendOnce(text: "make\r") { ended.append($0) }
                case .report: s.send(report: Array("\u{1b}[I".utf8)) { left += 1 }
                case .text: s.send(text: "x")
                }
                XCTAssertTrue(s.hasPendingInput, what)
                switch behind {
                case "wake": s.wake()
                case "drop": link.sockets[0].abort()
                case "frame": s.leftFront()
                default:
                    link.disconnect()
                    link.connect()
                    XCTAssertEqual(s.isFenced, went == .text, "\(what): only typed text has a screen to keep")
                }
                if behind == "drop" { s.wake() }
                await settle()
                XCTAssertEqual(link.inputTrace, [], what)
                XCTAssertEqual(left, 0, what)
                XCTAssertEqual(ended, went == .once ? [.unsent] : [], what)
                XCTAssertEqual(ran, went == .action ? [false] : [], what)
                switch went {
                case .key, .text: XCTAssertEqual(notices, [.stillReconnecting], what)
                case .action: XCTAssertEqual(notices, [.actionNotSent(action: "dev_layout", title: nil)], what)
                default: XCTAssertEqual(notices, [], what)
                }
                if behind == "frame" { s.wake() }
                let back = await eventually {
                    while link.sockets.last!.waitingPings > 0 { link.sockets.last!.pong() }
                    return s.isCurrent
                }
                XCTAssertTrue(back, what)
                await settle()
                XCTAssertEqual(link.written, [], what)
                XCTAssertFalse(s.hasPendingInput, what)
            }
        }
    }

    /// The hold of a click or an answer is over, and its screen isn't current any more, or was not for a while.
    func testWhatGoesOnceIsAskedAgainAfterItsHold() async {
        for cameBack in [true, false] {
            let link = FakeLink()
            let (s, _, log) = await current(link)
            log.held.insert(.seconds(2))
            var ended: [TerminalStream.Delivery] = []
            s.sendOnce(text: "\r", hold: { .seconds(2) }, still: { true }) { ended.append($0) }
            await settle()
            s.wake()
            await settle()
            if cameBack {
                link.sockets[0].pong()
                let down = await isDown(s)
                XCTAssertTrue(down)
            }
            log.release(.seconds(2))
            await settle()
            XCTAssertEqual(ended, [.unsent], "came back: \(cameBack)")
            XCTAssertEqual(link.written, [])
        }
    }

    /// The write that was out is answered while the app is away. What waits behind it stays until the return
    /// has shown that the program wrote nothing meanwhile: what it wrote was on no screen.
    func testQueuedInputWaitsUnderAKeptFrame() async {
        for came in [false, true] {
            notices = []
            let link = FakeLink()
            let (s, sink, _) = await current(link)
            sink.screenItHeld = true
            link.held = [Self.write]
            s.send(text: "a")
            s.send(text: "\r")
            await settle()
            s.leftFront()
            XCTAssertFalse(s.isCurrent)
            if came { link.sockets[0].push([0x3f]) }
            link.held = []
            link.release()
            await settle()
            XCTAssertEqual(link.written, ["a"], "a question would be on no screen yet")
            s.wake()
            await settle()
            XCTAssertEqual(link.written, ["a"])
            link.sockets[0].pong()
            let down = await isDown(s)
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.written, came ? ["a"] : ["a", "\r"])
            XCTAssertEqual(notices, came ? [.paneChanged] : [])
        }
    }

    /// The fence showed as the pane left, and the frame hid a question. The return uncovers that, the person
    /// answers it, and then the program is back at the screen the fence kept.
    func testAnAnswerToWhatTheFrameHidIsRefused() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        sink.screenItHeld = true
        s.wake()
        await settle()
        s.leftFront()
        link.sockets[0].push([0x3f])
        s.screenFollows()
        await settle()
        s.wake()
        s.send(text: "y")
        XCTAssertEqual(notices, [.paneChanged])
        link.sockets[0].push([0x61])
        await settle()
        while link.sockets[0].waitingPings > 0 {
            link.sockets[0].pong()
            await settle()
        }
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [])
        s.send(text: "z")
        XCTAssertEqual(link.written, ["z"])
    }

    /// The link says only after a boundary that it never took a key. The key goes again if the screen it was typed
    /// at is there still, and nothing but that fence stood between.
    func testAKeyTheLinkNeverTookGoesOnlyOverItsOwnScreen() async {
        for since in ["nothing", "a question", "a pong", "a client"] {
            notices = []
            let link = FakeLink()
            let (s, sink, _) = await current(link)
            link.held = [Self.write]
            s.send(text: "y")
            await settle()
            if since == "a client" {
                sink.screenItHeld = true
                link.clientGeneration += 1
            }
            link.connect()
            XCTAssertTrue(s.isFenced, "\(since): its screen is kept")
            if since == "a question" { link.sockets[0].push([0x3f]) }
            await settle()
            if since == "a pong" {
                link.sockets[0].pong()
                await settle()
                XCTAssertTrue(s.isFenced, "nobody knows yet what the key did")
            }
            link.held = []
            link.fail(RexError.unsent("socket is not connected"))
            await settle()
            if since == "a client" { link.sockets[1].push(Wire.opening) }
            let back = await eventually {
                while link.sockets.last!.waitingPings > 0 { link.sockets.last!.pong() }
                return s.isCurrent
            }
            XCTAssertTrue(back, since)
            await settle()
            // The fake counts the first time too.
            let goes = since == "nothing" || since == "a pong"
            XCTAssertEqual(link.written, goes ? ["y", "y"] : ["y"], since)
            XCTAssertEqual(notices.count, goes ? 0 : 1, since)
            if since == "a question" { XCTAssertEqual(notices, [.paneChanged], since) }
        }
    }

    /// An action had its turn, and the connection went before it left. The Return that is typed next was meant to
    /// follow it.
    func testAReturnTypedBehindAnActionRefusedAtItsTurnGoesWithIt() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        s.perform(action: "dev_layout", args: nil, first: { link.disconnect() }) { _ in }
        await settle()
        XCTAssertEqual(notices, [.actionNotSent(action: "dev_layout", title: nil)])
        s.send(text: "\r")
        link.connect()
        await settle()
        link.sockets[0].pong()
        let back = await eventually { s.isCurrent }
        XCTAssertTrue(back)
        await settle()
        XCTAssertEqual(link.inputTrace, [])
        XCTAssertEqual(notices.count, 1)
        s.send(text: "y")
        XCTAssertEqual(link.written, ["y"])
    }

    /// Compose opens again with a message that had its turn: the notice says why.
    func testAMessageRefusedAtItsTurnSaysSo() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.startsNow = false
        var ended: [TerminalStream.Delivery] = [], noticesThen = 0
        s.send(Array("hello".utf8), thenAlone: [0x0d], ended: {
            ended.append($0)
            noticesThen = self.notices.count
        })
        s.wake()
        await settle()
        XCTAssertEqual(ended, [.unsent])
        XCTAssertEqual(noticesThen, 0, "the notice comes last, or the sender's own would take its place")
        XCTAssertEqual(notices, [.stillReconnecting])
        XCTAssertEqual(link.written, [])
    }

    /// A click or a turn of the wheel is right for its own screen only. It waits for no other, takes nothing typed
    /// along and is worth no notice, in the queue or at its turn.
    func testAReportIsGoneOnceItsScreenMayBeBehind() async {
        let click = "\u{1b}[<0;1;1M"
        for hadItsTurn in [false, true] {
            for over in ["wake", "reconnect", "park"] {
                let what = "turn: \(hadItsTurn), \(over)"
                notices = []
                let link = FakeLink()
                let (s, sink, _) = await current(link)
                sink.screenItHeld = true
                if hadItsTurn { link.startsNow = false } else {
                    link.held = [Self.write]
                    s.send(text: "a")
                    await settle()
                }
                XCTAssertTrue(s.send(report: Array(click.utf8)), what)
                switch over {
                case "wake": s.wake()
                case "reconnect": link.connect()
                default: s.park()
                }
                if over != "park" { s.send(text: "b") }
                link.held = []
                if !hadItsTurn { link.release() }
                await settle()
                if over == "park" { s.unpark() }
                let back = await eventually {
                    while link.sockets.last!.waitingPings > 0 { link.sockets.last!.pong() }
                    return s.isCurrent
                }
                XCTAssertTrue(back, what)
                await settle()
                XCTAssertEqual(link.written, (hadItsTurn ? [] : ["a"]) + (over == "park" ? [] : ["b"]), what)
                XCTAssertEqual(notices, [], what)
            }
        }
    }

    /// The first of those who waited types, or takes the screen away: the next one is asked about anew.
    func testEachWaiterRunsOverACurrentScreen() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        s.wake()
        var ran: [Int] = []
        s.whenCurrent {
            ran.append(1)
            s.wake()
        }
        s.whenCurrent { ran.append(2) }
        await settle()
        link.sockets[0].pong()
        _ = await eventually { ran == [1] }
        await settle()
        XCTAssertEqual(ran, [1])
        while link.sockets[0].waitingPings > 0 { link.sockets[0].pong() }
        let done = await eventually { ran == [1, 2] }
        XCTAssertTrue(done)
    }

    /// The palette's pick is refused offline like a key's action: the line typed before it doesn't run without it.
    func testAPalettePickMadeOfflineEndsWhatWasTypedBeforeIt() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.disconnect()
        var ran: [Bool] = []
        s.send(text: "rm x")
        s.perform(action: "pane.clear", args: nil, origin: .palette, title: "Clear", ended: { ran.append($0) }) { _ in }
        s.send(text: "\r")
        XCTAssertEqual(ran, [false])
        XCTAssertEqual(notices, [.stillReconnecting])
        link.connect()
        await settle()
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.inputTrace, [])
    }

    // MARK: Which streams are current

    /// Parked while the app was away, with its frame kept. Nobody wakes a parked stream.
    func testAPaneParkedWithAKeptFrameIsCurrentAgain() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        s.leftFront()
        s.park()
        XCTAssertFalse(s.isCurrent)
        s.unpark()
        let asked = await eventually { link.sockets.count == 2 && link.sockets[1].waitingPings == 1 }
        XCTAssertTrue(asked)
        link.sockets[1].pong()
        let back = await eventually { s.isCurrent }
        XCTAssertTrue(back)
        s.send(text: "x")
        XCTAssertEqual(link.written, ["x"])
    }

    func testAParkedStreamThatIsRestartedIsCurrentAgain() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        s.park()
        s.restart()
        XCTAssertFalse(s.isParked)
        XCTAssertTrue(s.control.stream(block: s.blockID) === s)
        let open = await eventually { link.sockets.count == 2 }
        XCTAssertTrue(open)
        link.sockets[1].push(Wire.opening)
        let asked = await eventually { link.sockets[1].waitingPings == 1 }
        XCTAssertTrue(asked)
        link.sockets[1].pong()
        let back = await eventually { s.isCurrent }
        XCTAssertTrue(back)
        XCTAssertTrue(s.send(report: Array("\u{1b}[<0;1;1M".utf8)))
    }

    /// A stream that stopped or whose pane closed shows nothing that is current. It takes no input, runs
    /// nobody who waits, and keeps nothing for the next start.
    func testAStreamThatIsOverIsNotCurrent() async {
        for over in ["stop", "park", "closed"] {
            let link = FakeLink()
            let (s, sink, _) = await current(link)
            XCTAssertTrue(s.isCurrent)
            link.held = [Self.write]
            s.send(text: "a")
            s.send(text: "b")
            await settle()
            switch over {
            case "stop": s.stop()
            case "park": s.park()
            default:
                link.sockets[0].drop(code: 4000)
                let ended = await eventually { sink.statuses.last == .ended("pane closed") }
                XCTAssertTrue(ended)
            }
            var ran = 0
            s.whenCurrent { ran += 1 }
            XCTAssertFalse(s.isCurrent, over)
            XCTAssertFalse(s.send(text: "c"), over)
            XCTAssertFalse(s.send(report: Array("\u{1b}[<0;1;1M".utf8)), over)
            link.held = []
            link.release()
            await settle()
            XCTAssertEqual(link.written, ["a"], over)
            XCTAssertFalse(s.hasPendingInput, over)
            XCTAssertEqual(ran, 0, over)
        }
    }

    // MARK: The stamp

    /// The answer came between the question and the person's yes, and another prompt in front of it. Nobody had
    /// seen that fence.
    func testAStampFromBehindAQuietFenceIsOldOnceThatIsDown() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        await reconnect(link)
        XCTAssertFalse(s.isFenced)
        let stamp = s.inputStamp
        link.sockets[0].push([0x3f])
        link.sockets[0].pong()
        let back = await eventually { s.isCurrent }
        XCTAssertTrue(back)
        XCTAssertNotEqual(s.inputStamp, stamp)
    }

    func testAStampFromBeforeAKeptFrameIsOld() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        let stamp = s.inputStamp
        s.leftFront()
        XCTAssertNotEqual(s.inputStamp, stamp)
        XCTAssertFalse(s.inputStamp.isSameBehindFence(as: stamp))
    }

    /// A message begun behind such a fence is compared with the screen of that moment, not with the one that is
    /// there as it has been saved.
    func testAMessageIsForTheScreenItWasBegunAt() async {
        for changed in [true, false] {
            notices = []
            let link = FakeLink()
            let (s, _, _) = await current(link)
            await reconnect(link)
            s.holdScreen()
            let stamp = s.inputStamp
            if changed { link.sockets[0].push([0x3f]) }
            await settle()
            XCTAssertEqual(s.inputStamp, stamp)
            var ended: [TerminalStream.Delivery] = []
            s.send(Array("hello".utf8), thenAlone: [0x0d], still: { s.inputStamp.isSameBehindFence(as: stamp) }, ended: { ended.append($0) })
            link.sockets[0].pong()
            let done = await eventually { !ended.isEmpty }
            XCTAssertTrue(done)
            XCTAssertEqual(ended, [changed ? .unsent : .delivered])
            XCTAssertEqual(notices, changed ? [.paneChanged] : [])
        }
    }

    // MARK: A screen that changed before anything was typed

    /// The replay shows a question, the person answers that, and then it goes back to the screen of before.
    func testAnAnswerToAScreenTheFenceDidNotKeepIsRefused() async {
        for sinkEndsItsHold in [false, true] {
            notices = []
            let link = FakeLink()
            let (s, sink, log) = await current(link)
            s.wake()
            await settle()
            if sinkEndsItsHold { s.screenFollows() } else { log.release(.seconds(1)) }
            await settle()
            sink.screenItHeld = false
            link.sockets[0].push([0x3f])
            await settle()
            XCTAssertEqual(notices, [], "nothing was typed")
            s.send(text: "y")
            XCTAssertEqual(notices, [.paneChanged])
            s.send(text: "\r")
            sink.screenItHeld = true
            link.sockets[0].push([0x61])
            await settle()
            link.sockets[0].pong()
            let down = await isDown(s)
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.written, [])
            XCTAssertEqual(notices, [.paneChanged], "one notice")
            s.send(text: "z")
            XCTAssertEqual(link.written, ["z"])
        }
    }

    /// What changed the screen had come before the key, and was parsed after it.
    func testAScreenThatChangesByWhatCameBeforeTheKeyEndsItToo() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        await reconnect(link)
        sink.parsesLate = true
        link.sockets[0].push([0x3f])
        await settle()
        s.send(text: "y")
        sink.parsesLate = false
        sink.finishParsing()
        await settle()
        XCTAssertEqual(notices, [], "the screen keeps still for a second")
        log.release(.seconds(1))
        let told = await eventually { self.notices == [.paneChanged] }
        XCTAssertTrue(told, "nothing more came")
    }

    // MARK: The check

    /// The old route's round trip says nothing of the new one's.
    func testAPongFromBeforeTheRouteChangedMeasuresNothing() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.sockets[0].drop()
        let resumed = await eventually { link.sockets.count == 2 && link.sockets[1].pings == 1 }
        XCTAssertTrue(resumed)
        let socket = link.sockets[1]
        s.control.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
        pass(.milliseconds(1400), s)
        socket.pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        s.wake()
        await settle()
        let asked = socket.pings
        socket.push([0x61])
        await settle()
        pass(.milliseconds(450), s)
        socket.pong()
        await settle()
        XCTAssertEqual(socket.pings, asked + 1, "it is old on a fast route")
    }

    /// Ctrl-C went, and took its deadline with it. What is typed next has its own.
    func testWhatIsTypedAfterACtrlCThatPassedHasADeadline() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.wake()
        link.sockets[0].push([0x61])
        await settle()
        s.send(text: "\u{3}")
        await settle()
        XCTAssertEqual(link.written, [], "not a second old")
        pass(.milliseconds(1100), s)
        s.send(text: "\u{3}")
        await settle()
        XCTAssertEqual(link.written, ["\u{3}\u{3}"])
        let asked = log.asked.filter { $0 == Self.deadline }.count
        s.send(text: "x")
        await settle()
        XCTAssertEqual(log.asked.filter { $0 == Self.deadline }.count, asked + 1)
        log.release(Self.deadline)
        let told = await eventually { !self.notices.isEmpty }
        XCTAssertTrue(told)
    }

    /// A new client took the return. The next loss is an ordinary one, with the long patience.
    func testAReturnEndsWithANewClientToo() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.control.enteredBackground()
        link.disconnect()
        s.control.wake()
        link.clientGeneration += 1
        link.connect()
        let open = await eventually { link.sockets.count == 2 }
        XCTAssertTrue(open)
        link.sockets[1].push(Wire.opening)
        let back = await eventually {
            while link.sockets[1].waitingPings > 0 { link.sockets[1].pong() }
            return s.isCurrent
        }
        XCTAssertTrue(back)
        await reconnect(link)
        log.release(s.wakeTimeout)
        log.release(s.wakeGrace)
        await settle()
        XCTAssertFalse(link.sockets[1].aborted)
    }

    // MARK: What Ctrl-C may pass

    /// A key let go offline, long after its press went through the last fence.
    func testAReleaseThatRaisesTheNextFenceWaitsBehindIt() async {
        let link = FakeLink()
        let s = await flooded(link)
        s.send(text: Self.press)
        await settle()
        let down = await eventually {
            while link.sockets[0].waitingPings > 0 { link.sockets[0].pong() }
            return s.isCurrent
        }
        XCTAssertTrue(down)
        link.disconnect()
        s.send(text: Self.release)
        link.connect()
        await settle()
        XCTAssertEqual(link.written, [Self.press], "its pong is still to come")
    }

    /// A Ctrl-C that may pass waits behind a write that is out. Its permission goes with the client, the
    /// screen, the stream and the pane, and the Ctrl-C with it, and its release is a key like any other.
    func testAPermittedCtrlCDoesNotOutliveWhatItWasFor() async {
        for end in ["client", "cover", "restart", "closed", "drop"] {
            notices = []
            let link = FakeLink()
            let (s, sink, _) = await current(link)
            link.held = [Self.write]
            s.send(text: "a")
            s.wake()
            link.sockets[0].push([0x61])
            await settle()
            pass(.seconds(2), s)
            s.send(text: Self.press)
            XCTAssertEqual(notices, [])
            switch end {
            case "client":
                link.clientGeneration += 1
                link.connect()
            case "cover": s.screenCovered()
            case "restart": s.restart()
            case "closed": link.sockets[0].drop(code: 4000)
            default: link.sockets[0].drop()
            }
            s.send(text: Self.release)
            await settle()
            link.held = []
            link.release()
            await settle()
            XCTAssertEqual(link.written, ["a"], end)
            if end != "drop" { XCTAssertEqual(notices.count, 1, end) }
            if end == "closed" {
                XCTAssertEqual(sink.statuses.last, .ended("pane closed"))
                continue
            }
            // The screen that comes is another one.
            let back = await eventually {
                let socket = link.sockets.last!
                if link.sockets.count > 1, socket.isHello, sink.statuses.last == .live, !s.isCurrent, socket.waitingPings == 0, socket.pings == 0 {
                    socket.push(Wire.opening)
                }
                while socket.waitingPings > 0 { socket.pong() }
                return s.isCurrent
            }
            XCTAssertTrue(back, end)
            await settle()
            XCTAssertEqual(link.written, ["a"], end)
            XCTAssertEqual(notices.count, 1, end)
        }
    }
}
