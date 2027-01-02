import XCTest
@testable import RexKit

/// A pane's return to the front: the question to its data socket (`SocketWatch`), which alone says when
/// the pane is current, and the comparison with the frame that was kept on show meanwhile.
@MainActor
final class StreamReturnTests: XCTestCase {
    typealias Sink = StreamFenceTests.Sink
    private static let write = "com.superlogical.terminal.write"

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

    /// A live stream with a current screen. Its pongs, the waits of a check and the life of held
    /// keys pass only when the test says so.
    private func current(_ link: FakeLink, policy: ReconnectPolicy = .standard) async -> (TerminalStream, Sink, SleepLog) {
        let sink = Sink()
        let (s, log) = makeStream(link: link, sink: sink, policy: policy)
        log.held = [typedLife, s.wakeTimeout, s.wakeGrace, longSilence]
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

    /// The socket answers every ping from here on, until the fence is down.
    private func answers(_ link: FakeLink, _ s: TerminalStream) async -> Bool {
        await eventually {
            while let socket = link.sockets.last, socket.waitingPings > 0 { socket.pong() }
            return !s.isFenced
        }
    }

    // MARK: What lowers the fence

    func testASnapshotsEndLeavesTheFenceUpUntilThePong() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        s.restart()
        let live = await eventually { link.sockets.count == 2 && sink.statuses.last == .live }
        XCTAssertTrue(live)
        s.wake()
        await settle()
        link.sockets[1].push(Wire.opening)
        await settle()
        XCTAssertTrue(s.isFenced, "the snapshot may be all that the dead socket still held")
        // The return's own ping left before the snapshot's end: its pong says nothing of what followed.
        link.sockets[1].pong()
        await settle()
        XCTAssertTrue(s.isFenced)
        link.sockets[1].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
    }

    func testAScreenReadsEndLeavesTheFenceUpUntilThePong() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.replies["com.superlogical.terminal.size"] = ["columns": 80, "rows": 24]
        link.replies["com.superlogical.terminal.format"] = ["content": "read"]
        link.held = ["com.superlogical.terminal.format"]
        s.snapshotRestoreFailed(of: s.snapshotSerial)
        let asked = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(asked)
        s.wake()
        await settle()
        link.release()
        await settle()
        XCTAssertTrue(s.isFenced)
        link.sockets[0].pong()
        await settle()
        XCTAssertTrue(s.isFenced, "from before the read's end")
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
    }

    // MARK: Two returns

    func testAnOlderReturnsPongDoesNotAnswerForANewerOne() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        s.wake()
        await settle()
        s.wake()
        await settle()
        s.send(text: "x")
        link.sockets[0].pong()
        await settle()
        XCTAssertTrue(s.isFenced)
        XCTAssertEqual(link.written, [])
        link.sockets[0].pong()
        let sent = await eventually { link.written == ["x"] }
        XCTAssertTrue(sent)
    }

    func testAnOlderReturnsWaitDoesNotDropTheSocketOfANewerOne() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.wake()
        await settle()
        pass(.seconds(1), s)
        log.held.insert(.seconds(1))
        s.wake()
        await settle()
        log.release(s.wakeTimeout)
        await settle()
        XCTAssertFalse(link.sockets[0].aborted)
        log.release(.seconds(1))
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped)
    }

    /// The socket broke with a message behind it that nobody has read. The RESUME counts that.
    func testAPingThatFailsThrowsNoMessageAway() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        s.pauseReading()
        link.sockets[0].push([0x61])
        link.sockets[0].push([0x62])
        link.sockets[0].pingPlan = .fail
        s.wake()
        await settle()
        XCTAssertFalse(link.sockets[0].aborted)
        s.resumeReading()
        let resumed = await eventually { link.sockets.count == 2 && link.sockets[1].isResume }
        XCTAssertTrue(resumed)
        XCTAssertEqual(link.sockets[1].resumeCount, UInt64(Wire.opening.count) + 2)
    }

    /// The socket failed, and nothing else says so. It has half a second, whatever comes, is asked or is
    /// unread meanwhile.
    func testASocketWhosePingFailedIsGoneAfterItsOneWait() async {
        for meanwhile in ["nothing", "a byte", "another question", "nobody reads"] {
            let link = FakeLink()
            let (s, _, log) = await current(link)
            link.sockets[0].pingPlan = .failAlone
            s.wake()
            await settle()
            if meanwhile == "nobody reads" { s.pauseReading() }
            link.sockets[0].pingPlan = .held
            if meanwhile == "a byte" { link.sockets[0].push([0x61]) }
            if meanwhile == "another question" { link.connect() }
            await settle()
            XCTAssertFalse(link.sockets[0].aborted, meanwhile)
            log.release(s.wakeGrace)
            await settle()
            XCTAssertTrue(link.sockets[0].aborted, meanwhile)
            s.resumeReading()
            let resumed = await eventually { link.sockets.count == 2 && link.sockets[1].isResume }
            XCTAssertTrue(resumed, meanwhile)
        }
    }

    // MARK: The judgement

    func testASocketIsKeptWhileItsBytesComeAndForAMinuteAtMost() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        link.plans = [.silent]
        s.wake()
        // A look every 2.5 s: the 24th is at one minute.
        for look in 1...24 {
            let waits = await eventually { log.asked.filter { $0 == s.wakeTimeout }.count == look }
            XCTAssertTrue(waits, "look \(look)")
            XCTAssertFalse(link.sockets[0].aborted, "look \(look)")
            guard waits else { return }
            // Only now: a byte read before the look began would count for the one before.
            link.sockets[0].push([0x61])
            await settle()
            pass(s.wakeTimeout, s)
            log.release(s.wakeTimeout)
        }
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped)
        XCTAssertTrue(s.isFenced)
        XCTAssertFalse(link.sockets[0].closed, "the server keeps the stream")
    }

    func testASocketThatFallsSilentIsDroppedOneWaitLater() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.wake()
        link.sockets[0].push([0x61])
        await settle()
        log.release(s.wakeTimeout)
        await settle()
        XCTAssertFalse(link.sockets[0].aborted)
        log.release(s.wakeTimeout)
        let resumed = await eventually { link.sockets.count == 2 && link.sockets[1].isResume }
        XCTAssertTrue(resumed)
    }

    /// No pong comes while a message is unread, so a paused pane says nothing about its socket.
    func testAPausedPaneIsJudgedOnlyOnceItReadsAgain() async {
        for pausedAtTheLook in [true, false] {
            let link = FakeLink()
            let (s, _, log) = await current(link)
            s.pauseReading()
            s.wake()
            await settle()
            if !pausedAtTheLook { s.resumeReading() }
            await settle()
            log.release(s.wakeTimeout)
            await settle()
            if pausedAtTheLook {
                XCTAssertFalse(link.sockets[0].aborted, "paused")
                s.resumeReading()
                await settle()
                XCTAssertFalse(link.sockets[0].aborted, "it has a whole wait from here")
                log.release(s.wakeTimeout)
            }
            let resumed = await eventually { link.sockets.count == 2 && link.sockets[1].isResume }
            XCTAssertTrue(resumed, "silent: dropped")
        }
    }

    func testNoSocketIsDroppedInTheBackgroundAndTheReturnJudgesIt() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.wake()
        await settle()
        s.control.enteredBackground()
        log.release(s.wakeTimeout)
        await settle()
        XCTAssertFalse(link.sockets[0].aborted)
        s.wake()
        s.control.wake()
        link.connect()
        await settle()
        XCTAssertFalse(link.sockets[0].aborted)
        log.release(s.wakeGrace)
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped)
    }

    /// A late control pong asks nothing of a pane that is fenced for its own loading, or asked already.
    func testALateControlPongLeavesAPaneAloneThatIsLoadingOrChecked() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        s.wake()
        await settle()
        s.controlLate()
        await settle()
        XCTAssertEqual(link.sockets[0].pings, 2, "its first screen's and its check's, which goes on")
        link.sockets[0].pong()
        var down = await isDown(s)
        XCTAssertTrue(down)
        // Its snapshot is under way.
        s.restart()
        let live = await eventually { link.sockets.count == 2 && sink.statuses.last == .live }
        XCTAssertTrue(live)
        s.controlLate()
        await settle()
        XCTAssertEqual(link.sockets[1].pings, 0)
        link.sockets[1].pingPlan = .answer
        link.sockets[1].push(Wire.opening)
        down = await isDown(s)
        XCTAssertTrue(down)
        // The read of its screen is.
        link.replies["com.superlogical.terminal.size"] = ["columns": 80, "rows": 24]
        link.replies["com.superlogical.terminal.format"] = ["content": "read"]
        link.held = ["com.superlogical.terminal.format"]
        s.snapshotRestoreFailed(of: s.snapshotSerial)
        let asked = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(asked)
        s.controlLate()
        await settle()
        XCTAssertEqual(link.sockets[1].pings, 1, "its snapshot's end")
        link.release()
        down = await isDown(s)
        XCTAssertTrue(down)
    }

    /// A snapshot's messages are whole ones of up to 64 KiB, and nothing shows of one before its end.
    func testAReturnInASnapshotAllowsTheConnectDeadlinesSilence() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        s.restart()
        let live = await eventually { link.sockets.count == 2 && sink.statuses.last == .live }
        XCTAssertTrue(live)
        s.wake()
        await settle()
        log.release(s.wakeTimeout)
        await settle()
        XCTAssertFalse(link.sockets[1].aborted)
        log.release(typedLife)
        let dropped = await eventually { link.sockets[1].aborted }
        XCTAssertTrue(dropped, "a dead one is still found")
    }

    /// The app leaves again while a return's check is open, and the pong of that check comes there.
    func testAPongThatComesWhileTheFrameIsKeptLowersNothing() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        sink.screenItHeld = true
        s.wake()
        await settle()
        s.send(text: "x")
        s.leftFront()
        s.control.enteredBackground()
        link.sockets[0].pong()
        await settle()
        XCTAssertTrue(s.isFenced)
        XCTAssertEqual(link.written, [])
        // The return asks again, and that pong is the one that counts.
        s.wake()
        await settle()
        XCTAssertEqual(link.sockets[0].pings, 3, "one at its first screen, two returns")
        XCTAssertEqual(link.written, [])
        link.sockets[0].pong()
        let sent = await eventually { link.written == ["x"] }
        XCTAssertTrue(sent)
        XCTAssertFalse(s.isFenced)
    }

    // MARK: The control connection

    /// The data socket answered before the control connection was replaced: it is the old client's all
    /// the same, and nothing queued may go to a pane that shows a stream the server has ended.
    func testANewClientsWelcomeEndsASocketThatHadAnswered() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        s.wake()
        await settle()
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        link.disconnect()
        s.send(text: "x")
        link.clientGeneration += 1
        link.plans = [.silent]
        link.connect()
        XCTAssertTrue(s.isFenced)
        XCTAssertTrue(link.sockets[0].aborted)
        let again = await eventually { link.sockets.count == 2 && !link.sockets[1].sent.isEmpty }
        XCTAssertTrue(again)
        XCTAssertTrue(link.sockets.last?.isHello == true)
        await settle()
        XCTAssertEqual(link.written, [])
    }

    /// A paused pane has not read what the program asks now, nor that its socket ended behind it. The
    /// control connection goes on with the same client before it reads again.
    func testAReturnTypedOfflineWaitsForAPausedPane() async {
        for ended in [false, true] {
            notices = []
            let link = FakeLink()
            let (s, sink, _) = await current(link)
            s.pauseReading()
            // One message is still taken: it was being waited for.
            link.sockets[0].push([0x61])
            await settle()
            link.sockets[0].push([0x62])
            if ended { link.sockets[0].drop() }
            link.disconnect()
            s.send(text: "\r")
            link.connect()
            await settle()
            XCTAssertEqual(link.written, [], "socket ended: \(ended)")
            XCTAssertTrue(s.isFenced)
            s.resumeReading()
            if !ended {
                await settle()
                link.sockets[0].pong()
            } else {
                let resumed = await eventually { link.sockets.count == 2 && link.sockets[1].pings == 1 }
                XCTAssertTrue(resumed)
                link.sockets[1].pong()
            }
            let down = await isDown(s)
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(sink.fed, 2)
            XCTAssertEqual(link.written, [], "socket ended: \(ended)")
            XCTAssertEqual(notices, [.paneChanged])
        }
    }

    /// Only the control connection was lost. A pane nobody types into shows no fence for it, and what waits
    /// for its screen to be current waits for its socket's answer.
    func testAHealthyPaneNobodyTypesIntoShowsNoFenceForALostConnection() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        let fences = sink.fence.count, pings = link.sockets[0].pings
        link.disconnect()
        link.sockets[0].push([0x61])
        await settle()
        link.connect()
        var uploads = 0
        s.whenCurrent { uploads += 1 }
        await settle()
        XCTAssertEqual(uploads, 0)
        link.sockets[0].pong()
        let sent = await eventually { uploads == 1 }
        XCTAssertTrue(sent)
        XCTAssertEqual(link.sockets[0].pings, pings + 1)
        XCTAssertEqual(sink.fence.count, fences)
        s.send(text: "x")
        let typed = await eventually { link.written == ["x"] }
        XCTAssertTrue(typed)
    }

    /// The answer has output in front of it that the sink has yet to parse.
    func testWhatWaitsForACurrentPaneWaitsUntilItShowsWhatCame() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        link.disconnect()
        link.connect()
        var uploads = 0
        s.whenCurrent { uploads += 1 }
        sink.parsesLate = true
        link.sockets[0].push([0x3f])
        await settle()
        link.sockets[0].pong()
        let asked = await eventually { sink.waitingForParse > 0 }
        XCTAssertTrue(asked)
        XCTAssertEqual(uploads, 0)
        sink.parsesLate = false
        sink.finishParsing()
        let sent = await eventually { uploads == 1 }
        XCTAssertTrue(sent)
    }

    /// The window left the front, and shows the frame of that moment until `wake()`.
    func testWhatWaitsForACurrentPaneWaitsForAKeptFrameToGo() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        s.leftFront()
        link.disconnect()
        link.connect()
        var uploads = 0
        s.whenCurrent { uploads += 1 }
        await settle()
        link.sockets[0].pong()
        await settle()
        XCTAssertEqual(uploads, 0)
        s.wake()
        await settle()
        link.sockets[0].pong()
        let sent = await eventually { uploads == 1 }
        XCTAssertTrue(sent)
    }

    /// Typed without a connection, or before the socket has answered for it: the fence is up from the first
    /// key, whose screen is the one that counts. All of it goes once, in order, if that is the screen in
    /// the end. A second loss changes nothing.
    func testWhatWasTypedOfflineGoesOnlyOverTheSameScreen() async {
        enum Came: CaseIterable { case nothing, theSame, aQuestion, work }
        for came in Came.allCases {
            for lostTwice in [false, true] {
                for messages in [false, true] {
                    notices = []
                    let what = "\(came), lost twice: \(lostTwice), messages: \(messages)"
                    let link = FakeLink()
                    let (s, sink, _) = await current(link)
                    sink.screenItHeld = came == .nothing || came == .theSame
                    var ended: [TerminalStream.Delivery] = []
                    func type(_ text: String) {
                        if messages { s.send(Array(text.utf8), thenAlone: [0x0d], ended: { ended.append($0) }) } else { s.send(text: text) }
                    }
                    let fences = sink.fence.count
                    link.disconnect()
                    type("a")
                    XCTAssertTrue(s.isFenced, what)
                    if came != .nothing { link.sockets[0].push([0x61]) }
                    await settle()
                    type("b")
                    link.connect()
                    await settle()
                    if lostTwice {
                        link.disconnect()
                        link.connect()
                        await settle()
                        link.sockets[0].pong()
                        await settle()
                        XCTAssertTrue(s.isFenced, "\(what): that pong is from before the second loss")
                    }
                    type("c")
                    if came == .work { for _ in 0..<5 { link.sockets[0].push([0x2e]) } }
                    await settle()
                    XCTAssertEqual(link.written, [], what)
                    link.sockets[0].pong()
                    let down = await isDown(s)
                    XCTAssertTrue(down, what)
                    await settle()
                    let goes = came == .nothing || came == .theSame
                    XCTAssertEqual(link.written, goes ? messages ? ["a", "\r", "b", "\r", "c", "\r"] : ["abc"] : [], what)
                    XCTAssertEqual(notices, goes ? [] : [.paneChanged], what)
                    XCTAssertEqual(ended, messages ? .init(repeating: goes ? .delivered : .unsent, count: 3) : [], what)
                    XCTAssertEqual(sink.fence.count, fences + 2, "\(what): one fence, one screen to compare with")
                }
            }
        }
    }

    /// Nothing came, so there is no quiet to wait for behind the answer: only that of the sink's parsing.
    func testNothingIsWaitedForBehindTheAnswerWhenNothingCame() async {
        for came in [false, true] {
            let link = FakeLink()
            let (s, sink, log) = await current(link)
            sink.screenItHeld = true
            log.held.insert(s.fence.timing.quiet)
            log.held.insert(s.fence.timing.cap)
            link.disconnect()
            s.send(text: "x")
            if came { link.sockets[0].push([0x61]) }
            await settle()
            link.connect()
            await settle()
            link.sockets[0].pong()
            await settle()
            XCTAssertEqual(link.written, came ? [] : ["x"])
            log.release(s.fence.timing.quiet)
            let sent = await eventually { link.written == ["x"] }
            XCTAssertTrue(sent)
        }
    }

    /// The connection broke as a key left, and never took it: it is judged with what is typed behind it.
    func testAKeyTheConnectionNeverTookIsJudgedToo() async {
        for same in [true, false] {
            notices = []
            let link = FakeLink()
            let (s, sink, _) = await current(link)
            sink.screenItHeld = same
            link.failures[Self.write] = [RexError.unsent("socket is not connected")]
            s.send(text: "a")
            link.disconnect()
            let up = await eventually { s.isFenced }
            XCTAssertTrue(up)
            s.send(text: "b")
            link.sockets[0].push([0x61])
            await settle()
            link.connect()
            await settle()
            link.sockets[0].pong()
            let down = await isDown(s)
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.written.joined(), same ? "ab" : "")
            XCTAssertEqual(notices, same ? [] : [.paneChanged])
        }
    }

    /// The connection broke as something left that is not sent later. The key behind it goes with it.
    func testAKeyBehindInputThatNeverLeftGoesWithIt() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.startsNow = false
        var ended: [TerminalStream.Delivery] = []
        s.sendOnce(text: "1") { ended.append($0) }
        s.send(text: "a")
        link.disconnect()
        let told = await eventually { !self.notices.isEmpty }
        XCTAssertTrue(told)
        link.connect()
        await settle()
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(ended, [.unsent])
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [.stillReconnecting])
    }

    /// Whatever acts on the screen as it is now is refused until the socket has answered.
    func testWhatIsNoKeyIsRefusedUntilTheAnswer() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        let fences = sink.fence.count
        link.disconnect()
        XCTAssertFalse(s.send(report: Array("\u{1b}[<0;1;1M".utf8)))
        link.connect()
        var ended: [TerminalStream.Delivery] = [], ran: [Bool] = []
        XCTAssertFalse(s.sendOnce(text: "1") { ended.append($0) })
        XCTAssertFalse(s.send(report: Array("\u{1b}[<0;1;1M".utf8)))
        XCTAssertEqual(notices, [], "neither says so itself")
        s.perform(action: "dev_layout", args: nil, ended: { ran.append($0) }) { _ in }
        s.forward(key: ["key": "a"])
        XCTAssertEqual(ended, [.unsent])
        XCTAssertEqual(ran, [false])
        XCTAssertEqual(notices, [.stillReconnecting], "one for both")
        await settle()
        link.sockets[0].pong()
        await settle()
        XCTAssertEqual(link.inputTrace, [])
        XCTAssertEqual(sink.fence.count, fences)
        XCTAssertTrue(s.send(report: Array("\u{1b}[<0;1;1M".utf8)))
    }

    /// A pane that ran on off screen comes back during that wait: one fence, which that answer lowers.
    func testAWarmReturnDuringTheWaitRaisesOneFence() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        let fences = sink.fence.count
        link.disconnect()
        link.connect()
        s.returned()
        await settle()
        XCTAssertTrue(s.isFenced, "its socket has yet to answer")
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(sink.fence.count, fences + 2)
    }

    /// The check was open as the app left the front: the return's short patience holds for it.
    func testACheckLeftOpenInTheBackgroundIsJudgedAsAReturn() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        link.disconnect()
        link.connect()
        await settle()
        s.control.enteredBackground()
        s.wake()
        s.control.wake()
        link.connect()
        await settle()
        XCTAssertFalse(link.sockets[0].aborted)
        log.release(s.wakeGrace)
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped)
    }

    /// Where the connection goes on in the background, the socket is asked there as well.
    func testACheckAsksInTheBackgroundWhereTheConnectionWorksOn() async {
        var policy = ReconnectPolicy.standard
        policy.worksInBackground = true
        let link = FakeLink()
        let (s, _, _) = await current(link, policy: policy)
        s.control.enteredBackground()
        let pings = link.sockets[0].pings
        link.disconnect()
        link.connect()
        await settle()
        XCTAssertEqual(link.sockets[0].pings, pings + 1)
    }

    /// A snapshot that ends after a return is progress like any other: a socket that is silent behind it has the
    /// return's short time, and the check isn't begun anew.
    func testASnapshotsEndLeavesTheReturnsCheckAsItIs() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        s.restart()
        let live = await eventually { link.sockets.count == 2 && sink.statuses.last == .live }
        XCTAssertTrue(live)
        s.wake()
        await settle()
        link.sockets[1].push(Wire.opening)
        await settle()
        // The wait that the return began, in the snapshot.
        log.release(typedLife)
        await settle()
        XCTAssertFalse(link.sockets[1].aborted)
        log.release(s.wakeTimeout)
        let dropped = await eventually { link.sockets[1].aborted }
        XCTAssertTrue(dropped)
    }

    /// A control connection that is lost again and again doesn't start the socket's minute over.
    func testTheMinuteIsNotStartedOver() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        for _ in 0..<2 {
            link.disconnect()
            link.connect()
            await settle()
            pass(.seconds(25), s)
            // It lives, and never answers.
            link.sockets[0].push([0x61])
            await settle()
        }
        log.release(longSilence)
        await settle()
        XCTAssertFalse(link.sockets[0].aborted)
        // Ten seconds are left of it.
        log.release(typedLife)
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped)
    }

    /// Only what a pong took beyond the link's own round trip is its age.
    func testAFarComputersPongIsNotOldForTheDistance() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        // A socket whose first pong is still to come.
        link.sockets[0].drop()
        let resumed = await eventually { link.sockets.count == 2 && link.sockets[1].pings == 1 }
        XCTAssertTrue(resumed)
        func comeBack(_ took: Duration, output: Bool) async -> Int {
            let pings = link.sockets[1].pings
            s.wake()
            await settle()
            if output { link.sockets[1].push([0x61]) }
            await settle()
            pass(took, s)
            while link.sockets[1].waitingPings > 0 {
                link.sockets[1].pong()
                await settle()
                if link.sockets[1].pings - pings > 1 { break }
            }
            return link.sockets[1].pings - pings
        }
        let idle = await comeBack(.milliseconds(700), output: false)
        XCTAssertEqual(idle, 1)
        let short = await comeBack(.milliseconds(840), output: true)
        XCTAssertEqual(short, 1)
        let long = await comeBack(.milliseconds(860), output: true)
        XCTAssertEqual(long, 2)
        link.sockets[1].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
    }

    /// Nothing is asked in the background, and the return asks once.
    func testACheckAsksNothingInTheBackground() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.disconnect()
        link.connect()
        await settle()
        let pings = link.sockets[0].pings
        s.control.enteredBackground()
        link.sockets[0].pong()
        await settle()
        XCTAssertEqual(link.sockets[0].pings, pings)
        s.wake()
        await settle()
        XCTAssertEqual(link.sockets[0].pings, pings + 1)
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
    }

    func testASnapshotThatEndsInTheBackgroundIsAskedAboutAtTheReturn() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        s.restart()
        let live = await eventually { link.sockets.count == 2 && sink.statuses.last == .live }
        XCTAssertTrue(live)
        s.control.enteredBackground()
        link.sockets[1].push(Wire.opening)
        await settle()
        XCTAssertEqual(link.sockets[1].pings, 0)
        XCTAssertTrue(s.isFenced)
        s.wake()
        await settle()
        XCTAssertEqual(link.sockets[1].pings, 1)
        link.sockets[1].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
    }

    /// A paused pane is not judged, whatever the check is for.
    func testAPausedPaneIsNotJudgedAfterItsSnapshotEither() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.restart()
        let open = await eventually { link.sockets.count == 2 }
        XCTAssertTrue(open)
        link.sockets[1].push(Wire.opening)
        let asked = await eventually { link.sockets[1].pings == 1 }
        XCTAssertTrue(asked)
        s.pauseReading()
        await settle()
        log.release(longSilence)
        await settle()
        XCTAssertFalse(link.sockets[1].aborted, "paused")
        s.resumeReading()
        await settle()
        XCTAssertFalse(link.sockets[1].aborted, "it has a whole wait from here")
        log.release(longSilence)
        let dropped = await eventually { link.sockets[1].aborted }
        XCTAssertTrue(dropped, "silent")
    }

    /// The control connection was replaced before it gave its verdict, by one that goes on with the
    /// same client or by one with a new one.
    func testAFreshWelcomeSettlesACheckThatWaitedForTheVerdict() async {
        for sameClient in [true, false] {
            let link = FakeLink()
            let (s, _, log) = await current(link)
            s.control.enteredBackground()
            s.wake()
            await settle()
            s.control.wake()
            if !sameClient { link.clientGeneration += 1 }
            link.connect()
            await settle()
            if sameClient {
                XCTAssertFalse(link.sockets[0].aborted)
                log.release(s.wakeGrace)
            }
            let again = await eventually { link.sockets.count == 2 && !link.sockets[1].sent.isEmpty }
            XCTAssertTrue(again, "same client: \(sameClient)")
            guard again else { continue }
            XCTAssertTrue(link.sockets[0].aborted)
            XCTAssertEqual(link.sockets[1].isResume, sameClient)
        }
    }

    /// A message came before that connection was replaced, and its next one may take longer than the moment.
    func testWhatCameBeforeAFreshWelcomeCountsForTheReturn() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.control.enteredBackground()
        s.wake()
        await settle()
        link.sockets[0].push([0x61])
        await settle()
        s.control.wake()
        link.connect()
        await settle()
        log.release(s.wakeGrace)
        await settle()
        XCTAssertFalse(link.sockets[0].aborted)
        log.release(s.wakeTimeout)
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped, "silent since")
    }

    /// The screen is read on the control connection: that it came says nothing of the pane's socket.
    func testAScreenReadGivesADeadSocketNoMoreTime() async {
        for readFirst in [true, false] {
            let link = FakeLink()
            let (s, _, log) = await current(link)
            link.replies["com.superlogical.terminal.size"] = ["columns": 80, "rows": 24]
            link.replies["com.superlogical.terminal.format"] = ["content": "read"]
            link.held = ["com.superlogical.terminal.format"]
            s.snapshotRestoreFailed(of: s.snapshotSerial)
            let asked = await eventually { link.waitingCount == 1 }
            XCTAssertTrue(asked)
            s.control.enteredBackground()
            s.wake()
            s.control.wake()
            if readFirst { link.release() }
            await settle()
            link.connect()
            await settle()
            if !readFirst { link.release() }
            await settle()
            XCTAssertFalse(link.sockets[0].aborted, "read first: \(readFirst)")
            log.release(s.wakeGrace)
            let dropped = await eventually { link.sockets[0].aborted }
            XCTAssertTrue(dropped, "read first: \(readFirst)")
        }
    }

    /// It failed just before the app left, or while it was away. Nothing that socket says later counts, and the return
    /// drops it at once, however soon.
    func testASocketWhosePingFailedIsStillGoneAfterTheBackground() async {
        for (failsAway, away) in [(false, Duration.seconds(5)), (false, .milliseconds(100)), (true, .milliseconds(100)), (true, .seconds(5))] {
            let what = "failed in the background: \(failsAway), away for \(away)"
            let link = FakeLink()
            let (s, _, log) = await current(link)
            // What is left of its reader's time after the shorter absence doesn't pass either.
            log.held.insert(s.wakeGrace - .milliseconds(100))
            s.wake()
            await settle()
            if !failsAway { link.sockets[0].failPing() }
            await settle()
            s.control.enteredBackground()
            if failsAway { link.sockets[0].failPing() }
            pass(away, s)
            await settle()
            XCTAssertFalse(link.sockets[0].aborted, "nothing is judged there, \(what)")
            let pings = link.sockets[0].pings
            s.wake()
            await settle()
            XCTAssertTrue(link.sockets[0].aborted, what)
            XCTAssertEqual(link.sockets[0].pings, pings, what)
            XCTAssertTrue(s.isFenced, what)
        }
    }

    func testALateControlPongMakesThePaneProveItself() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.controlLate()
        XCTAssertTrue(s.isFenced)
        s.send(text: "x")
        await settle()
        XCTAssertEqual(link.written, [])
        link.sockets[0].pong()
        let sent = await eventually { link.written == ["x"] }
        XCTAssertTrue(sent)
        // And one that can't, after the program answered that key: nothing typed is open.
        link.sockets[0].push([0x78])
        await settle()
        s.controlLate()
        await settle()
        log.release(s.wakeTimeout)
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped)
    }

    /// The pane came back, or the connection did, a moment before the control connection's pong was late. The pong of
    /// that question left before the program wrote one of its own: no key goes at a prompt that nobody has seen.
    func testALateControlPongAsksAnOpenQuestionAfresh() async {
        for isReturn in [true, false] {
            notices = []
            let link = FakeLink()
            let (s, _, _) = await current(link)
            pass(.seconds(11), s)
            if isReturn { s.returnedWarm() } else { link.connect() }
            await settle()
            s.controlLate()
            await settle()
            s.send(text: "\r")
            link.sockets[0].pong()
            await settle()
            XCTAssertEqual(link.written, [], "return: \(isReturn)")
            link.sockets[0].push([0x3f])
            await settle()
            let down = await answers(link, s)
            XCTAssertTrue(down, "return: \(isReturn)")
            await settle()
            XCTAssertEqual(link.written, [], "return: \(isReturn)")
            XCTAssertEqual(notices, [.paneChanged], "return: \(isReturn)")
        }
    }

    /// Nobody typed at it, so it has the short time of any check from then on.
    func testALateControlPongFindsADeadSocketThatIsBeingAsked() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        pass(.seconds(11), s)
        s.returnedWarm()
        await settle()
        s.controlLate()
        await settle()
        log.release(s.wakeTimeout)
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped)
    }

    // MARK: Ctrl-C

    /// Comes back to a pane that writes and writes, `after` so long.
    private func flooded(_ link: FakeLink, after: Duration = .milliseconds(1100)) async -> (TerminalStream, Sink) {
        let (s, sink, _) = await current(link)
        s.wake()
        link.sockets[0].push([0x61])
        await settle()
        pass(after, s)
        return (s, sink)
    }

    /// The first pong is old by then, so it is asked again.
    private func pongs(_ link: FakeLink) async {
        link.sockets[0].pong()
        await settle()
        link.sockets[0].pong()
    }

    private static let press = "\u{1b}[99;5u", again = "\u{1b}[99;5:2u", release = "\u{1b}[99;5:3u"

    /// Each form goes, its release with it, and nothing else does.
    func testCtrlCPassesAFloodInEveryForm() async {
        for (press, release) in [("\u{3}", nil), (Self.press, nil), (Self.press, Self.release), (Self.again, Self.release),
                                 ("\u{1b}[99;69u", "\u{1b}[99;69:3u"), ("\u{1b}[27;5;99~", nil)] as [(String, String?)] {
            notices = []
            let link = FakeLink()
            let (s, _) = await flooded(link)
            s.send(text: press)
            s.send(text: "\r")
            if let release { s.send(text: release) }
            for other in ["\u{1b}[99;6u", "\u{1b}[99;7u", "\u{1b}", "\u{1b}[A", "\u{1b}[200~\u{3}\u{1b}[201~"] { s.send(text: other) }
            await settle()
            XCTAssertEqual(link.written.joined(), press + (release ?? ""))
            XCTAssertTrue(s.isFenced)
            XCTAssertEqual(notices, [])
            await pongs(link)
            let down = await isDown(s)
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.written.joined(), press + (release ?? ""))
            XCTAssertEqual(notices, [.paneChanged], "for the Return and the rest")
        }
    }

    /// The pong is there, or the fence down, before the key is let go or its press has left.
    func testAReleaseFollowsItsPressPastTheEndOfTheFlood() async {
        for fenceIsDown in [false, true] {
            // While the press is out the fence stays up.
            for pressIsOut in fenceIsDown ? [false] : [false, true] {
                notices = []
                let what = "fence down: \(fenceIsDown), press out: \(pressIsOut)"
                let link = FakeLink()
                let (s, sink, log) = await current(link)
                log.held.formUnion([s.fence.timing.quiet, s.fence.timing.cap])
                s.wake()
                link.sockets[0].push([0x61])
                await settle()
                pass(.seconds(2), s)
                if pressIsOut { link.held = [Self.write] }
                s.send(text: Self.press)
                await settle()
                if pressIsOut { link.sockets[0].pong() } else { await pongs(link) }
                await settle()
                XCTAssertTrue(s.isFenced, what)
                if !fenceIsDown { s.send(text: Self.release) }
                if pressIsOut {
                    link.held = []
                    link.release()
                    await settle()
                    XCTAssertTrue(s.isFenced, what)
                    while link.sockets[0].waitingPings > 0 {
                        link.sockets[0].pong()
                        await settle()
                    }
                }
                log.release(s.fence.timing.quiet)
                let down = await isDown(s)
                XCTAssertTrue(down, what)
                if fenceIsDown { s.send(text: Self.release) }
                await settle()
                XCTAssertEqual(link.written, [Self.press, Self.release], what)
                XCTAssertEqual(notices, [], what)
                XCTAssertEqual(sink.fence.last, false)
            }
        }
    }

    /// Before the second is over Ctrl-C is a key like any other, and its release shares its fate: held with
    /// it, gone with it, and not sent alone once the fence is down.
    func testAReleaseIsNotSentWithoutItsPress() async {
        for letGoBehindTheFence in [true, false] {
            notices = []
            let link = FakeLink()
            let (s, _) = await flooded(link, after: .milliseconds(500))
            s.send(text: Self.press)
            if letGoBehindTheFence { s.send(text: Self.release) }
            await settle()
            await pongs(link)
            let down = await isDown(s)
            XCTAssertTrue(down)
            if !letGoBehindTheFence { s.send(text: Self.release) }
            s.send(text: Self.press)
            s.send(text: Self.release)
            await settle()
            XCTAssertEqual(link.written.joined(), Self.press + Self.release)
            XCTAssertEqual(notices, [.paneChanged])
        }
    }

    /// Pressed again and again, or held down, also while the first one's write is out and from before the
    /// second was over: every one goes, in order, and nobody is told that something was not sent.
    func testRapidCtrlCsAllGoAndSayNothing() async {
        let link = FakeLink()
        let (s, _) = await flooded(link, after: .milliseconds(900))
        s.send(text: Self.press)
        s.send(text: Self.release)
        pass(.milliseconds(200), s)
        link.held = [Self.write]
        var typed = Self.press + Self.release
        for key in [Self.press, Self.again, Self.again, Self.release, Self.press, Self.release, "\u{3}", "\u{3}"] {
            s.send(text: key)
            typed += key
            await settle()
        }
        link.held = []
        link.release()
        await settle()
        XCTAssertEqual(link.written.joined(), typed)
        XCTAssertEqual(link.written.count, 2, "what waits goes in one write")
        XCTAssertEqual(notices, [])
        XCTAssertTrue(s.isFenced)
    }

    /// What was typed before it is dropped, once, with one notice, wherever it waits.
    func testCtrlCTakesNothingTypedBeforeItAlong() async {
        for queued in [false, true] {
            notices = []
            let link = FakeLink()
            let (s, _, _) = await current(link)
            link.held = [Self.write]
            if queued { for key in ["a", "b"] { s.send(text: key) } }
            s.wake()
            link.sockets[0].push([0x61])
            await settle()
            pass(.seconds(2), s)
            if !queued { s.send(text: "b") }
            s.send(text: Self.press)
            link.held = []
            if queued { link.release() }
            await settle()
            XCTAssertEqual(link.written, (queued ? ["a"] : []) + [Self.press])
            XCTAssertEqual(notices, [.paneChanged])
        }
    }

    /// Text that happens to be Ctrl-C and comes as a message, or is held with one, doesn't take its way, and
    /// a message ends exactly once.
    func testAMessageNeverPassesAsCtrlC() async {
        for text in ["\u{3}", Self.press] {
            for typedAfter in [false, true] {
                notices = []
                let link = FakeLink()
                let (s, _) = await flooded(link)
                var ended: [TerminalStream.Delivery] = []
                XCTAssertTrue(s.send(Array(text.utf8), thenAlone: [], ended: { ended.append($0) }))
                XCTAssertEqual(ended, [])
                if typedAfter { s.send(text: "\u{3}") }
                await settle()
                XCTAssertEqual(link.written, typedAfter ? ["\u{3}"] : [])
                await pongs(link)
                let down = await isDown(s)
                XCTAssertTrue(down)
                await settle()
                XCTAssertEqual(ended, [.unsent])
                XCTAssertEqual(link.written, typedAfter ? ["\u{3}"] : [])
                XCTAssertEqual(notices, [.paneChanged])
            }
        }
    }

    /// Without a connection it is a key like any other.
    func testCtrlCWaitsForAConnection() async {
        let link = FakeLink()
        let (s, _) = await flooded(link)
        link.disconnect()
        s.send(text: Self.press)
        s.send(text: Self.release)
        link.connect()
        await settle()
        XCTAssertEqual(link.written, [])
        s.send(text: Self.press)
        s.send(text: Self.release)
        await settle()
        XCTAssertEqual(link.written.joined(), String(repeating: Self.press + Self.release, count: 2), "the check is that old, and here is the connection")
    }

    /// No pong can come any more, though the socket's reader hasn't said so yet: a Ctrl-C waits like any key then, also
    /// one that was let past before and waits behind a write, and also once another socket carries the stream.
    func testCtrlCDoesNotPassASocketWhosePingFailed() async {
        for waitsBehindAWrite in [false, true] {
            let what = "behind a write: \(waitsBehindAWrite)"
            let link = FakeLink()
            let (s, _) = await flooded(link)
            if waitsBehindAWrite {
                link.held = [Self.write]
                s.send(text: "\u{3}")
                await settle()
                s.send(text: Self.press)
            }
            link.sockets[0].failPing()
            await settle()
            if waitsBehindAWrite {
                link.held = []
                link.release()
            } else {
                s.send(text: Self.press)
            }
            await settle()
            let before = waitsBehindAWrite ? ["\u{3}"] : []
            XCTAssertEqual(link.written, before, what)
            XCTAssertFalse(link.sockets[0].aborted, "its reader has its time, \(what)")
            logs.last?.release(s.wakeGrace)
            let resumed = await eventually { link.sockets.count == 2 && link.sockets[1].isResume }
            XCTAssertTrue(resumed, what)
            await settle()
            XCTAssertEqual(link.written, before, what)
        }
    }

    // MARK: The frame kept on show

    private enum Typed: CaseIterable { case held, queued }

    /// Leaves the front with a frame kept, comes back, and types: behind the fence, or before it
    /// behind a write that was out. Ends with the fence down.
    private func returnFromAKeptFrame(_ typed: Typed, sameScreen: Bool, dropped: Bool) async -> (FakeLink, Sink) {
        notices = []
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        sink.screenItHeld = sameScreen
        if typed == .queued {
            link.held = [Self.write]
            s.send(text: "a")
            _ = await eventually { link.waitingCount == 1 }
            s.send(text: "x")
        }
        s.leftFront()
        // The program writes while the app still runs. Nobody sees it.
        link.sockets[0].push([0x61])
        await settle()
        if dropped {
            link.plans = [.silent]
            link.sockets[0].drop()
            let opened = await eventually { link.sockets.count == 2 && link.sockets[1].sent.count == 1 }
            XCTAssertTrue(opened)
        }
        s.wake()
        await settle()
        if typed == .held { s.send(text: "x") }
        link.held = []
        if link.waitingCount > 0 { link.release() }
        await settle()
        if dropped {
            link.sockets[1].push(FakeLink.welcome())
            let asked = await eventually { link.sockets[1].pings == 1 }
            XCTAssertTrue(asked)
        }
        let down = await answers(link, s)
        XCTAssertTrue(down)
        await settle()
        return (link, sink)
    }

    /// What was typed before the pane left showed its fence, and what came since ends that without a look.
    func testAfterAKeptFrameInputGoesOnlyOverThatScreen() async {
        for typed in Typed.allCases {
            for dropped in [false, true] {
                for same in [true, false] {
                    let (link, sink) = await returnFromAKeptFrame(typed, sameScreen: same, dropped: dropped)
                    let what = "\(typed), dropped: \(dropped), same screen: \(same)"
                    let goes = same && typed == .held
                    XCTAssertEqual(link.written.contains("x"), goes, what)
                    XCTAssertEqual(notices, goes ? [] : [.paneChanged], what)
                    XCTAssertEqual(sink.screenAsked, typed == .held ? 1 : 0, what)
                }
            }
        }
    }

    /// What waits in the queue is judged as held keys are, also where the screen changed behind the fence.
    func testQueuedInputGoesWhenTheScreenBehindTheFenceEndsTheSame() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        sink.screenItHeld = true
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        s.send(text: "x")
        s.leftFront()
        s.wake()
        await settle()
        link.sockets[0].push([0x61])
        link.held = []
        link.release()
        await settle()
        let down = await answers(link, s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, ["a", "x"])
        XCTAssertEqual(notices, [])
    }

    func testTheScreenIsComparedOnlyWhenInputWaits() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        s.leftFront()
        s.wake()
        await settle()
        link.sockets[0].pong()
        var down = await isDown(s)
        XCTAssertTrue(down)
        XCTAssertEqual(sink.screenAsked, 0)
        s.wake()
        s.send(text: "x")
        await settle()
        link.sockets[0].pong()
        down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, ["x"])
        XCTAssertEqual(sink.screenAsked, 1)
    }

    /// A picture laid over the kept frame drops what waits, though the screen comes back the one the frame
    /// showed.
    func testNoComparisonSavesWhatACoverDrops() async {
        for covered in [false, true] {
            notices = []
            let link = FakeLink()
            let (s, sink, _) = await current(link)
            sink.screenItHeld = true
            s.leftFront()
            s.wake()
            s.send(text: "x")
            if covered { s.screenCovered() }
            s.send(text: "y")
            await settle()
            link.sockets[0].pong()
            let down = await isDown(s)
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.written, covered ? [] : ["xy"])
            XCTAssertEqual(notices, covered ? [.stillReconnecting] : [])
        }
    }
}
