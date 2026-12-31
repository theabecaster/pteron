import XCTest
@testable import RexKit

/// A pane's return to the front: the check of its data socket (`SocketCheck`), which alone says when
/// the pane is current, and the comparison with the frame that was kept on show meanwhile.
@MainActor
final class StreamReturnTests: XCTestCase {
    typealias Sink = StreamFenceTests.Sink
    private static let write = "com.superlogical.terminal.write"

    /// What a check allows between two messages of a snapshot.
    private static let inASnapshot = Duration.seconds(ReconnectPolicy.standard.connectDeadline)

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
    private func current(_ link: FakeLink) async -> (TerminalStream, Sink, SleepLog) {
        let sink = Sink()
        let (s, log) = makeStream(link: link, sink: sink)
        log.held = [s.fence.timing.heldLife, s.wakeTimeout, s.wakeGrace, Self.inASnapshot]
        logs.append(log)
        streams.append(s)
        s.onActionFailed = { [weak self] in self?.notices.append($0) }
        s.start()
        await catchUp(s, link)
        link.sockets[0].pingPlan = .held
        link.onOpen = { $0.pingPlan = .held }
        return (s, sink, log)
    }

    private func isDown(_ s: TerminalStream) async -> Bool { await eventually { !s.isFenced } }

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
        s.wakeTimeout = .milliseconds(2600)
        log.held.insert(.milliseconds(2600))
        s.wake()
        await settle()
        log.release(.milliseconds(2500))
        await settle()
        XCTAssertFalse(link.sockets[0].aborted)
        log.release(.milliseconds(2600))
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped)
    }

    // MARK: The judgement

    func testASocketIsKeptWhileItsBytesComeAndForAMinuteAtMost() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        link.plans = [.silent]
        s.wake()
        // A look every 2.5 s: the 24th is at one minute.
        for look in 1...24 {
            link.sockets[0].push([0x61])
            await settle()
            let waits = await eventually { log.asked.filter { $0 == s.wakeTimeout }.count == look }
            XCTAssertTrue(waits, "look \(look)")
            XCTAssertFalse(link.sockets[0].aborted, "look \(look)")
            guard waits else { return }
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
        s.control.wake()
        link.connect()
        await settle()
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
        log.release(Self.inASnapshot)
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

    /// Only the control connection was lost: the pane goes on, no fence rises, and what was typed goes
    /// once its socket has answered.
    func testAHealthyPaneKeepsWhatWasTypedOfflineAndShowsNoFence() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        log.held.insert(TerminalStream.proofWait)
        let fences = sink.fence.count
        link.sockets[0].push([0x61])
        await settle()
        link.disconnect()
        s.send(text: "x")
        link.connect()
        await settle()
        XCTAssertEqual(link.written, [])
        s.send(text: "y")
        link.sockets[0].pong()
        let sent = await eventually { link.written == ["xy"] }
        XCTAssertTrue(sent)
        log.release(TerminalStream.proofWait)
        await settle()
        XCTAssertEqual(sink.fence.count, fences)
        XCTAssertEqual(link.written, ["xy"])
        XCTAssertEqual(notices, [])
    }

    /// The program wrote after the key was typed: nobody saw that when they typed, and it is dropped with
    /// the notice, as behind the fence. The fence still doesn't rise for it.
    func testWhatWasTypedOfflineIsDroppedOnceThePaneChanged() async {
        for came in ["offline", "in front of the pong", "after a key in front of it"] {
            notices = []
            let link = FakeLink()
            let (s, sink, log) = await current(link)
            log.held.insert(TerminalStream.proofWait)
            let fences = sink.fence.count
            link.disconnect()
            if came != "after a key in front of it" { s.send(text: "\r") }
            if came == "offline" { link.sockets[0].push([0x3f]) }
            await settle()
            link.connect()
            if came == "after a key in front of it" { s.send(text: "\r") }
            if came != "offline" { link.sockets[0].push([0x3f]) }
            await settle()
            link.sockets[0].pong()
            await settle()
            XCTAssertEqual(link.written, [], came)
            XCTAssertEqual(notices, [.paneChanged], came)
            XCTAssertEqual(sink.fence.count, fences, came)
            s.send(text: "y")
            let sent = await eventually { link.written == ["y"] }
            XCTAssertTrue(sent, came)
        }
    }

    /// A return's fence came down while the control connection was away. What the queue holds goes on
    /// waiting, and output from then on counts.
    func testWhatWaitsOfflineIsStillJudgedAfterAFenceCameDown() async {
        for changes in [false, true] {
            notices = []
            let link = FakeLink()
            let (s, _, _) = await current(link)
            link.disconnect()
            s.send(text: "\r")
            s.wake()
            await settle()
            link.sockets[0].pong()
            let down = await isDown(s)
            XCTAssertTrue(down)
            if changes { link.sockets[0].push([0x3f]) }
            await settle()
            link.connect()
            await settle()
            link.sockets[0].pong()
            await settle()
            XCTAssertEqual(link.written, changes ? [] : ["\r"])
            XCTAssertEqual(notices, changes ? [.paneChanged] : [])
        }
    }

    /// Output that came before the fence rose is no matter of the fence, which sees nothing change.
    func testAFenceThatRisesLaterDoesNotSaveWhatWasTypedAtAnOlderScreen() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        log.held.insert(TerminalStream.proofWait)
        link.disconnect()
        s.send(text: "\r")
        link.connect()
        await settle()
        link.sockets[0].push([0x3f])
        await settle()
        log.release(TerminalStream.proofWait)
        let up = await eventually { s.isFenced }
        XCTAssertTrue(up)
        s.send(text: "y")
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [.paneChanged])
    }

    /// Whatever would reach the program waits for the answer as typed keys do, and goes only if nothing
    /// came. A send of files waits too, and then goes.
    func testEverythingWaitsForTheAnswer() async {
        for changes in [false, true] {
            let link = FakeLink()
            let (s, _, log) = await current(link)
            log.held.insert(TerminalStream.proofWait)
            link.disconnect()
            link.connect()
            var ended: [TerminalStream.Delivery] = [], uploads = 0
            s.sendOnce(text: "1") { ended.append($0) }
            s.send(report: Array("\u{1b}[<0;1;1M".utf8))
            s.perform(action: "dev_layout", args: nil) { _ in }
            s.forward(key: ["key": "a"])
            s.whenCurrent { uploads += 1 }
            await settle()
            XCTAssertEqual(link.inputTrace, [])
            XCTAssertEqual(uploads, 0)
            if changes { link.sockets[0].push([0x3f]) }
            await settle()
            link.sockets[0].pong()
            let went = await eventually { uploads == 1 && ended.count == 1 }
            XCTAssertTrue(went)
            await settle()
            XCTAssertEqual(ended, [changes ? .unsent : .delivered])
            XCTAssertEqual(link.inputTrace, changes ? [] : ["w:1", "w:\u{1b}[<0;1;1M", "client.action", "client.key"])
        }
    }

    /// One that takes longer than that is fenced, and that same answer lowers the fence. What waited for
    /// the pane to be current goes on waiting with it.
    func testAPaneThatAnswersLateIsFencedMeanwhile() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        log.held.insert(TerminalStream.proofWait)
        let pings = link.sockets[0].pings
        link.disconnect()
        s.send(text: "x")
        link.connect()
        await settle()
        var uploads = 0
        s.whenCurrent { uploads += 1 }
        XCTAssertFalse(s.isFenced)
        log.release(TerminalStream.proofWait)
        let up = await eventually { s.isFenced }
        XCTAssertTrue(up)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(uploads, 0)
        link.sockets[0].pong()
        let sent = await eventually { link.written == ["x"] && uploads == 1 }
        XCTAssertTrue(sent)
        XCTAssertEqual(link.sockets[0].pings, pings + 1)
    }

    /// A pane that ran on off screen comes back during that wait: one fence, which that answer lowers.
    func testAWarmReturnDuringTheWaitRaisesOneFence() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        log.held.insert(TerminalStream.proofWait)
        let fences = sink.fence.count
        link.disconnect()
        link.connect()
        s.returned()
        await settle()
        XCTAssertTrue(s.isFenced, "its socket has yet to answer")
        log.release(TerminalStream.proofWait)
        await settle()
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(sink.fence.count, fences + 2)
    }

    /// Nothing is asked in the background, and the return asks once.
    func testACheckAsksNothingInTheBackground() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        log.held.insert(TerminalStream.proofWait)
        link.disconnect()
        link.connect()
        await settle()
        let pings = link.sockets[0].pings
        s.control.enteredBackground()
        log.release(TerminalStream.proofWait)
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

    /// A paused pane is not judged and asks nothing of the control connection, whatever the check is for.
    func testAPausedPaneIsNotJudgedAfterItsSnapshotEither() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        var probes = 0
        link.onProbe = {
            probes += 1
            return .answered
        }
        s.restart()
        let open = await eventually { link.sockets.count == 2 }
        XCTAssertTrue(open)
        link.sockets[1].push(Wire.opening)
        let asked = await eventually { link.sockets[1].pings == 1 }
        XCTAssertTrue(asked)
        s.pauseReading()
        await settle()
        log.release(Self.inASnapshot)
        await settle()
        XCTAssertEqual(probes, 0)
        s.resumeReading()
        await settle()
        XCTAssertFalse(link.sockets[1].aborted, "it has a whole wait from here")
        log.release(Self.inASnapshot)
        let dropped = await eventually { link.sockets[1].aborted }
        XCTAssertTrue(dropped, "silent, and the control connection answers")
        XCTAssertEqual(probes, 1)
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
        // And one that can't.
        s.controlLate()
        await settle()
        log.release(s.wakeTimeout)
        let dropped = await eventually { link.sockets[0].aborted }
        XCTAssertTrue(dropped)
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
        link.sockets.last?.pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        return (link, sink)
    }

    func testAfterAKeptFrameInputGoesOnlyOverThatScreen() async {
        for typed in Typed.allCases {
            for dropped in [false, true] {
                for same in [true, false] {
                    let (link, sink) = await returnFromAKeptFrame(typed, sameScreen: same, dropped: dropped)
                    let what = "\(typed), dropped: \(dropped), same screen: \(same)"
                    XCTAssertEqual(link.written.contains("x"), same, what)
                    XCTAssertEqual(notices, same ? [] : [.paneChanged], what)
                    XCTAssertEqual(sink.screenAsked, 1, what)
                }
            }
        }
    }

    /// What changed behind the fence is nothing the kept frame can answer for: queued input was
    /// typed at a screen from before it.
    func testInputQueuedBeforeTheScreenChangedBehindTheFenceStaysDropped() async {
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
        link.sockets[0].pong()
        let down = await isDown(s)
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, ["a"])
        XCTAssertEqual(notices, [.paneChanged])
    }

    func testAKeptFrameIsComparedForOneReturnOnlyAndOnlyWhenInputWaits() async {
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
        XCTAssertEqual(link.written, ["x"], "the user saw that screen, with no frame over it")
        XCTAssertEqual(sink.screenAsked, 0)
    }

    /// A picture laid over the kept frame, or input that was lost, drops whatever waits, though the
    /// screen comes back the one the frame showed.
    func testNoComparisonSavesWhatACoverOrALossDrops() async {
        for spoil in [nil, { $0.screenCovered() }, { $0.dropHeld() }] as [(@MainActor (CatchUpFence) -> Void)?] {
            let fence = CatchUpFence()
            // Only the keys' own expiry takes its time.
            fence.sleep = { time in if time < .seconds(1) { await Task.yield() } else { try? await Task.sleep(for: time) } }
            fence.sameScreen = { true }
            fence.inputWaits = { true }
            var flushed = 0, stale = 0
            fence.onFlush = { _ in flushed += 1 }
            fence.onStale = { stale += 1; return true }
            fence.raise(exact: true)
            fence.mustCompare()
            XCTAssertTrue(fence.hold([0x78]))
            spoil?(fence)
            XCTAssertTrue(fence.hold([0x79]))
            fence.arrived()
            let down = await eventually { !fence.isUp }
            XCTAssertTrue(down)
            XCTAssertEqual(flushed, spoil == nil ? 1 : 0)
            XCTAssertEqual(stale, spoil == nil ? 0 : 1)
        }
    }
}
