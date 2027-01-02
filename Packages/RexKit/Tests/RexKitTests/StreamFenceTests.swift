import XCTest
@testable import RexKit

/// The catch-up fence: no input reaches a program state the user has not seen.
@MainActor
final class StreamFenceTests: XCTestCase {
    private static let write = "com.superlogical.terminal.write"

    /// A sink that records the fence and lets a test hold back "everything is parsed".
    @MainActor
    final class Sink: TerminalSink {
        var fence: [Bool] = []
        var screens: [Bool] = []
        var statuses: [TerminalStream.Status] = []
        var fed = 0
        /// When true, `streamWhenParsed` waits for `finishParsing()`.
        var parsesLate = false
        /// What `streamShowsScreenItHeld` answers. Nil: the screen is the one on show if nothing came.
        var screenItHeld: Bool?
        /// Something came since the fence went up, or was still to be parsed then.
        private var moved = false
        private(set) var screenAsked = 0
        var fenceDown: (() -> Void)?
        func streamShowsScreenItHeld() -> Bool {
            screenAsked += 1
            return screenItHeld ?? !moved
        }
        private var parsed: [@MainActor () -> Void] = []
        private var unparsed = false

        func streamReset(cols: Int, rows: Int) { moved = true }
        func streamSnapshot(_ text: String) { moved = true }
        func streamGhosttySnapshot(_ part: GhosttySnapshotPart) -> Bool {
            moved = true
            return true
        }
        func streamFeed(_ bytes: UnsafeBufferPointer<UInt8>) {
            fed += bytes.count
            moved = true
            if parsesLate { unparsed = true }
        }
        func streamResized(cols: Int, rows: Int, owner: String?) { moved = true }
        func streamTheme(_ theme: JSONObject) {}
        func streamExited(code: Int?) {}
        func streamStatus(_ status: TerminalStream.Status) { statuses.append(status) }
        func streamFence(_ up: Bool, screen: Bool) {
            fence.append(up)
            screens.append(screen)
            if up { moved = unparsed }
            if !up { fenceDown?() }
        }
        func streamWhenParsed(_ done: @escaping @MainActor () -> Void) {
            if parsesLate { parsed.append(done) } else { done() }
        }
        var waitingForParse: Int { parsed.count }
        /// Answers the oldest question only.
        func finishOldest() {
            guard !parsed.isEmpty else { return }
            parsed.removeFirst()()
        }
        func finishParsing() {
            let p = parsed
            parsed = []
            unparsed = false
            for done in p { done() }
        }
    }

    /// What a message's `still` answers.
    @MainActor
    private final class Flag { var isUp = true }

    private var notices: [TerminalStream.Notice] = []
    private var streams: [TerminalStream] = []
    private var logs: [SleepLog] = []

    override func tearDown() async throws {
        for log in logs { log.release(.seconds(1)) }
        logs = []
    }

    private func stream(_ link: FakeLink, creator: String = "") -> (TerminalStream, Sink, SleepLog) {
        let sink = Sink()
        let (s, log) = makeStream(link: link, sink: sink, creator: creator)
        // What is typed waits so long at most. Here that does not pass by itself, so no test's outcome
        // depends on how fast the machine runs it.
        log.held = [typedLife]
        logs.append(log)
        s.onActionFailed = { [weak self] in self?.notices.append($0) }
        streams.append(s)
        return (s, sink, log)
    }

    /// A stream that is live with a current screen: its fence is down.
    private func current(_ link: FakeLink, creator: String = "") async -> (TerminalStream, Sink, SleepLog) {
        let (s, sink, log) = stream(link, creator: creator)
        s.start()
        await catchUp(s, link)
        return (s, sink, log)
    }

    /// Drops the data socket; the RESUME's socket answers only when the test says so.
    private func dropAndWaitForResume(_ link: FakeLink, _ s: TerminalStream) async -> FakeSocket {
        let before = link.sockets.count
        link.plans = [.silent]
        link.sockets.last?.drop()
        let opened = await eventually { link.sockets.count == before + 1 && link.sockets.last?.sent.count == 1 }
        XCTAssertTrue(opened)
        XCTAssertTrue(link.sockets.last?.isResume == true)
        XCTAssertTrue(s.isFenced)
        return link.sockets.last!
    }

    private var message: TerminalStream.Notice { .paneChanged }
    /// For keys dropped though nothing came: the stream was not back, or there was no screen.
    private var waiting: TerminalStream.Notice { .stillReconnecting }

    // MARK: Up and down

    func testAColdStartIsFencedUntilItsSnapshotHasArrived() async {
        let link = FakeLink()
        let (s, sink, _) = stream(link)
        XCTAssertFalse(s.isFenced)
        s.start()
        XCTAssertTrue(s.isFenced)
        _ = await eventually { sink.statuses.last == .live }
        await settle()
        XCTAssertTrue(s.isFenced, "a WELCOME alone is not a screen")
        await catchUp(s, link)
        XCTAssertEqual(sink.fence, [true, false])
        XCTAssertEqual(sink.screens.first, false, "nothing to show when it went up")
    }

    func testADropRaisesTheFenceAndTheResumeLowersIt() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        let socket = await dropAndWaitForResume(link, s)
        socket.push(FakeLink.welcome())
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        XCTAssertEqual(sink.fence, [true, false, true, false])
        XCTAssertEqual(sink.screens.last, true)
    }

    func testAWakeIsFencedUntilTheSocketAnswers() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.sockets[0].pingPlan = .answer
        s.wake()
        XCTAssertTrue(s.isFenced)
        s.send(text: "ls\r")
        let sent = await eventually { link.written == ["ls\r"] }
        XCTAssertTrue(sent, "an idle pane's keys arrive")
        XCTAssertFalse(s.isFenced)
        XCTAssertEqual(notices, [])
    }

    func testAWakeOnADeadSocketStaysFencedThroughTheResume() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        // The held keys' life does not run out here, however slow the machine.
        log.held = [typedLife]
        defer { log.release(typedLife) }
        link.sockets[0].pingPlan = .fail
        link.plans = [.silent]
        s.wake()
        s.send(text: "x")
        let resumed = await eventually { link.sockets.count == 2 && link.sockets[1].sent.count == 1 }
        XCTAssertTrue(resumed)
        await settle()
        XCTAssertTrue(s.isFenced)
        XCTAssertEqual(link.written, [])
        link.sockets[1].push(FakeLink.welcome())
        let sent = await eventually { link.written == ["x"] }
        XCTAssertTrue(sent)
    }

    func testTheFenceWaitsForTheSinkToParseWhatItHas() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        sink.parsesLate = true
        let socket = await dropAndWaitForResume(link, s)
        socket.push(FakeLink.welcome())
        let asked = await eventually { sink.waitingForParse > 0 }
        XCTAssertTrue(asked)
        await settle()
        XCTAssertTrue(s.isFenced, "unparsed output is not on the screen yet")
        sink.finishParsing()
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
    }

    func testOutputWhileTheSinkParsesStartsTheQuietWaitOver() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        sink.parsesLate = true
        let socket = await dropAndWaitForResume(link, s)
        socket.push(FakeLink.welcome())
        _ = await eventually { sink.waitingForParse > 0 }
        socket.push(Array("more".utf8))
        // The new output asks again, once it has been quiet.
        let again = await eventually { sink.fed == 4 && sink.waitingForParse == 2 }
        XCTAssertTrue(again)
        // The answer to the question asked before the output lowers nothing.
        sink.finishOldest()
        await settle()
        XCTAssertTrue(s.isFenced, "the screen changed after the sink was asked")
        sink.finishParsing()
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
    }

    // MARK: Hazard 1: typing on a stale screen

    func testAZeroByteCatchUpSendsHeldKeysInOrderOnce() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        // The held keys' life does not run out here, however slow the machine.
        log.held = [typedLife]
        defer { log.release(typedLife) }
        let socket = await dropAndWaitForResume(link, s)
        XCTAssertTrue(s.send(text: "g"))
        XCTAssertTrue(s.send(text: "it st"))
        XCTAssertTrue(s.send(text: "atus\r"))
        await settle()
        XCTAssertEqual(link.written, [], "nothing leaves behind the fence")
        socket.push(FakeLink.welcome())
        let sent = await eventually { !link.written.isEmpty }
        XCTAssertTrue(sent)
        await settle()
        XCTAssertEqual(link.written, ["git status\r"])
        XCTAssertEqual(notices, [])
    }

    func testBytesDuringTheFenceDropHeldKeysWithOneNotice() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "y\r")
        socket.push(FakeLink.welcome())
        socket.push(Array("Overwrite? [y/N] ".utf8))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        s.send(text: "after")
        _ = await eventually { !link.written.isEmpty }
        await settle()
        XCTAssertEqual(link.written, ["after"], "only what was typed at the current screen")
        XCTAssertEqual(notices, [message])
    }

    func testHeldKeysAreBoundariesAndTheirDropClearsGuesses() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        let echo = StreamEchoTests.Recorder()
        s.inputObserver = echo
        s.writeObserver = echo
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "y")
        XCTAssertEqual(echo.inputs, [.boundary(newLine: false)], "a key the fence holds is not queued now: a boundary")
        socket.push(FakeLink.welcome())
        socket.push(Array("changed".utf8))
        _ = await eventually { !s.isFenced }
        await settle()
        XCTAssertEqual(echo.clears, [.fence], "the drop clears every guess, once")
        XCTAssertEqual(link.written, [])
    }

    func testAResizeDuringTheFenceDropsHeldKeys() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "q")
        socket.push(FakeLink.welcome())
        socket.push(Wire.resize(cols: 100, rows: 30))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [message])
    }

    func testHeldKeysExpireAfterTheirLife() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "x")
        await settle()
        log.release(typedLife)
        let told = await eventually { self.notices == [self.waiting] }
        XCTAssertTrue(told)
        XCTAssertTrue(s.isFenced, "the fence itself stays up")
        // The rest of the line must not arrive alone.
        s.send(text: "yz\r")
        socket.push(FakeLink.welcome())
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [waiting])
    }

    func testAColdOpenDropsTypedKeys() async {
        let link = FakeLink()
        let (s, _, _) = stream(link)
        s.start()
        XCTAssertTrue(s.send(text: "rm -rf x\r"))
        await catchUp(s, link)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [waiting])
    }

    func testInputQueuedBeforeTheFenceGoesOnlyOverAnExactScreen() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        // Typed at a current screen, behind a write that is out.
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        s.send(text: "b")
        let socket = await dropAndWaitForResume(link, s)
        link.held = []
        link.release()
        await settle()
        XCTAssertEqual(link.written, ["a"], "b waits for the fence")
        socket.push(FakeLink.welcome())
        let sent = await eventually { link.written == ["a", "b"] }
        XCTAssertTrue(sent)
        XCTAssertEqual(notices, [])
    }

    /// "b" waits in the queue and Return is held: one line, judged as one.
    private func queuedAndHeld(_ link: FakeLink) async -> (TerminalStream, Sink, SleepLog, FakeSocket) {
        let (s, sink, log) = await current(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        s.send(text: "b")
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "\r")
        link.held = []
        link.release()
        await settle()
        return (s, sink, log, socket)
    }

    func testQueuedAndHeldKeysGoTogetherInOrderWhenTheScreenCameBackTheSame() async {
        let link = FakeLink()
        let (s, sink, _, socket) = await queuedAndHeld(link)
        sink.screenItHeld = true
        socket.push(FakeLink.welcome())
        socket.push(Array("redrawn".utf8))
        let sent = await eventually { !s.isFenced && !s.hasPendingInput }
        XCTAssertTrue(sent)
        await settle()
        XCTAssertEqual(link.written.joined(), "ab\r")
        XCTAssertEqual(notices, [])
    }

    func testQueuedAndHeldKeysAreDroppedTogether() async {
        // The screen changed, or the held key's life ran out over an exact screen.
        for changes in [true, false] {
            notices = []
            let link = FakeLink()
            let (s, _, log, socket) = await queuedAndHeld(link)
            if !changes {
                log.release(typedLife)
                let told = await eventually { self.notices == [self.waiting] }
                XCTAssertTrue(told)
            }
            socket.push(FakeLink.welcome())
            if changes { socket.push(Array("changed".utf8)) }
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.written, ["a"], "nothing was sent, as the notice says")
            XCTAssertEqual(notices, [changes ? message : waiting])
        }
    }

    // MARK: Whoever mirrors the program's line hears of every drop

    func testEveryDropOfTypedTextIsTold() async {
        var told = 0
        func fresh(_ link: FakeLink) async -> TerminalStream {
            let (s, _, _) = await current(link)
            told = 0
            s.onInputDropped = { told += 1 }
            return s
        }
        // Held, then dropped with the notice; and what the same fence drops silently after it.
        var link = FakeLink()
        var s = await fresh(link)
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "x")
        XCTAssertEqual(told, 0, "held is not dropped")
        s.noteFenceDrop()
        XCTAssertEqual(told, 1)
        s.send(text: "y")
        XCTAssertEqual(told, 2)
        socket.push(FakeLink.welcome())
        _ = await eventually { !s.isFenced }
        XCTAssertEqual(told, 2)
        // Queued offline, then parked; then typed at a stream that is set aside.
        link.disconnect()
        s.send(text: "z")
        XCTAssertEqual(told, 2, "it waits for the connection")
        s.park()
        XCTAssertEqual(told, 3)
        XCTAssertFalse(s.send(text: "z"))
        XCTAssertEqual(told, 4)
        // Refused, or lost on the way.
        for failure in [RexError(code: "not_found", message: "gone", status: 404), RexError.local("connection lost")] {
            link = FakeLink()
            s = await fresh(link)
            link.failures[Self.write] = [failure]
            s.send(text: "x")
            let heard = await eventually { told > 0 }
            XCTAssertTrue(heard, failure.code)
        }
        // Out at a park: told then, and its late failure says nothing of what is typed since.
        link = FakeLink()
        s = await fresh(link)
        link.held = [Self.write]
        s.send(text: "x")
        s.park()
        XCTAssertEqual(told, 1)
        s.unpark()
        let back = await eventually { link.sockets.count == 2 }
        XCTAssertTrue(back)
        await settle()
        link.disconnect()
        await settle()
        XCTAssertEqual(told, 1)
        // Not taken by the socket: it goes again, and nothing was dropped.
        link = FakeLink()
        s = await fresh(link)
        link.failures[Self.write] = [RexError.unsent("busy")]
        s.send(text: "x")
        let sent = await eventually { link.written == ["x"] && !s.hasPendingInput }
        XCTAssertTrue(sent)
        XCTAssertEqual(told, 0)
    }

    func testInputQueuedBeforeTheFenceIsDroppedWhenTheScreenChanged() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        s.send(text: "b")
        var ended: [Bool] = []
        s.perform(action: "pane.clear", args: nil, ended: { ended.append($0) }) { _ in }
        let socket = await dropAndWaitForResume(link, s)
        link.held = []
        link.release()
        socket.push(FakeLink.welcome())
        socket.push(Array("changed".utf8))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.inputTrace, ["w:a"])
        XCTAssertEqual(ended, [false])
        XCTAssertEqual(notices, [message])
    }

    // MARK: Hazard 2: keys encoded under stale modes

    func testAModeChangeDuringTheFenceDropsKeysEncodedBeforeIt() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        let socket = await dropAndWaitForResume(link, s)
        // An arrow key as the old screen's modes encode it.
        s.send(Array("\u{1b}[A".utf8))
        socket.push(FakeLink.welcome())
        // The program switched to application cursor keys meanwhile.
        socket.push(Array("\u{1b}[?1h".utf8))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [message])
    }

    // MARK: Hazard 3: reports at stale coordinates

    func testReportsAreDroppedWhileFencedNeverHeld() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        let click = Array("\u{1b}[<0;10;5M".utf8)
        XCTAssertTrue(s.send(report: click))
        _ = await eventually { link.written.count == 1 }
        let socket = await dropAndWaitForResume(link, s)
        XCTAssertFalse(s.send(report: click))
        socket.push(FakeLink.welcome())
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written.count, 1, "the report from behind the fence never arrives")
        XCTAssertEqual(notices, [], "a dropped report says nothing")
    }

    // MARK: Hazard 4: server actions bound to keys

    func testKeyBoundActionsAndForwardedKeysAreDroppedWhileFenced() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        let socket = await dropAndWaitForResume(link, s)
        var ended: [Bool] = []
        s.perform(action: "pane.clear", args: nil, ended: { ended.append($0) }) { _ in }
        s.forward(key: ["key": "F5"])
        s.perform(action: "pane.close", args: nil, origin: .palette, title: "Close Pane", ended: { ended.append($0) }) { _ in }
        socket.push(FakeLink.welcome())
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.inputTrace, [])
        XCTAssertEqual(ended, [false, false])
        XCTAssertEqual(notices, [waiting], "nothing had come yet: the stream was on its way back")
    }

    /// What changes while an action waits for its `first` drops it, from a key too: nothing sends
    /// it later, also when everything is back as it was by the time the wait ends.
    func testAnActionWhosePaneChangedWhileItWaitedNeverLeaves() async {
        for origin in [TerminalStream.ActionOrigin.key, .palette] {
            for change in ["nothing", "park", "park and back", "stop", "drop", "reconnect", "fence", "fence and down"] {
                let link = FakeLink()
                let (s, _, _) = await current(link)
                notices = []
                var waiting = true, begun = false, left = false
                var ended: [Bool] = []
                s.perform(action: "dev_layout", args: nil, origin: origin, title: "Dev Layout", first: {
                    begun = true
                    while waiting { try? await Task.sleep(for: .milliseconds(2)) }
                }, left: { left = true }, ended: { ended.append($0) }) { _ in }
                _ = await eventually { begun }
                switch change {
                case "park": s.park()
                case "park and back":
                    s.park()
                    s.unpark()
                case "stop": s.stop()
                case "drop": link.disconnect()
                case "reconnect":
                    link.disconnect()
                    link.connect()
                case "fence": _ = await dropAndWaitForResume(link, s)
                case "fence and down": await dropAndWaitForResume(link, s).push(FakeLink.welcome())
                default: break
                }
                if change != "fence" {
                    let down = await eventually { !s.isFenced }
                    XCTAssertTrue(down, change)
                }
                waiting = false
                _ = await eventually { !ended.isEmpty }
                if change == "drop" { link.connect() }
                await settle()
                let ran = change == "nothing"
                XCTAssertEqual(ended, [ran], "\(origin) \(change)")
                XCTAssertEqual(link.count("client.action"), ran ? 1 : 0, "\(origin) \(change)")
                XCTAssertEqual(left, ran, "\(origin) \(change)")
                // Nobody is told of a pane they left.
                let silent = ran || ["park", "park and back", "stop"].contains(change)
                XCTAssertEqual(notices, silent ? [] : [.actionNotSent(action: "dev_layout", title: origin == .palette ? "Dev Layout" : nil)],
                               "\(origin) \(change)")
                s.stop()
            }
        }
    }

    func testInputThatGoesOnceIsUnsentWhileFenced() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        _ = await dropAndWaitForResume(link, s)
        var got: [TerminalStream.Delivery] = []
        s.sendOnce(text: "\r") { got.append($0) }
        XCTAssertEqual(got, [.unsent])
        await settle()
        XCTAssertEqual(link.written, [])
    }

    // MARK: Fit claims

    func testAPendingClaimKeepsTheFenceUp() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        s.setClaimPending(true)
        let socket = await dropAndWaitForResume(link, s)
        socket.push(FakeLink.welcome())
        await settle()
        XCTAssertTrue(s.isFenced, "a resize is on its way")
        s.setClaimPending(false)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
    }

    func testOurOwnResizeEchoedWaitsTheLongerQuiet() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.setClaimPending(true)
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "k")
        socket.push(FakeLink.welcome())
        // At the size the pane had: no redraw to wait for (that is the next tests' case).
        socket.push(Wire.resize(cols: 80, rows: 24, owner: "client:test"))
        await settle()
        s.setClaimPending(false)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        XCTAssertTrue(log.asked.contains(.milliseconds(60)))
        await settle()
        XCTAssertEqual(link.written, [], "a resize is a change, ours too")
        XCTAssertEqual(notices, [message])
    }

    // MARK: Our resize's redraw (back from the background)

    /// A stream back from the background, fenced over the screen the user left, with keys typed
    /// at it and the claim's resize on its way. The program's redraw for it has not begun.
    private func backWithKeys(_ link: FakeLink, sameScreen: Bool) async -> (TerminalStream, Sink, SleepLog, FakeSocket) {
        let (s, sink, log) = await current(link)
        sink.screenItHeld = sameScreen
        // The program takes its time to lay out its redraw, and the redraw's cap is far off.
        log.held.formUnion([s.fence.timing.redrawStart, s.fence.timing.redrawCap])
        s.setClaimPending(true)
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "he")
        s.send(text: "llo")
        socket.push(FakeLink.welcome())
        // Our resize, from the 80x24 the pane had: the program redraws for it.
        socket.push(Wire.resize(cols: 60, rows: 40, owner: "client:test"))
        await settle()
        s.setClaimPending(false)
        await settle()
        return (s, sink, log, socket)
    }

    func testKeysTypedBeforeOurResizesRedrawArriveAfterItIntactAndInOrder() async {
        let link = FakeLink()
        let (s, sink, log, socket) = await backWithKeys(link, sameScreen: true)
        XCTAssertTrue(s.isFenced, "the program is still laying out its redraw")
        XCTAssertTrue(log.asked.contains(s.fence.timing.redrawStart))
        XCTAssertEqual(link.written, [])
        // The redraw comes, in pieces: nothing is dropped or sent in its middle.
        socket.push(Array("\u{1b}[2J\u{1b}[3J\u{1b}[H00001 a long transcript\r\n".utf8))
        socket.push(Array("00002 reprinted at the new width\r\n> ".utf8))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down, "down once the redraw went quiet")
        XCTAssertTrue(log.asked.contains(s.fence.timing.resizeQuiet))
        let sent = await eventually { link.written.joined() == "hello" }
        XCTAssertTrue(sent, "every key, in order, after the redraw: \(link.written)")
        XCTAssertEqual(sink.screenAsked, 1, "asked once, as the fence came down")
        XCTAssertEqual(notices, [])
    }

    func testKeysAreDroppedWhenTheScreenComesBackDifferent() async {
        let link = FakeLink()
        let (s, _, _, socket) = await backWithKeys(link, sameScreen: false)
        socket.push(Array("\u{1b}[2JDo you want to proceed?\r\n> 1. Yes".utf8))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [], "never sent to a screen the user didn't see")
        XCTAssertEqual(notices, [message])
    }

    func testOurResizeToTheSizeInPlaceWaitsForNoRedraw() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        log.held.formUnion([s.fence.timing.redrawStart, s.fence.timing.redrawCap])
        s.setClaimPending(true)
        let socket = await dropAndWaitForResume(link, s)
        socket.push(FakeLink.welcome())
        socket.push(Wire.resize(cols: 80, rows: 24, owner: "client:test"))
        await settle()
        s.setClaimPending(false)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down, "no size changed: the program has nothing to redraw")
        XCTAssertFalse(log.asked.contains(s.fence.timing.redrawStart))
    }

    /// A stream that resumes with a key typed at it and the claim's answer in, at the size the pane has. The
    /// answer came before the WELCOME, as on a slow link, or after the stream had arrived.
    private func resizedInPlace(_ link: FakeLink, answerFirst: Bool, creator: String = "") async -> (TerminalStream, Sink, SleepLog, FakeSocket) {
        let (s, sink, log) = await current(link, creator: creator)
        sink.screenItHeld = true
        log.held.formUnion([s.fence.timing.redrawStart, s.fence.timing.redrawCap])
        s.setClaimPending(true)
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "k")
        socket.pingPlan = .held
        func answer() {
            s.resizedBehindFence(cols: 80, rows: 24)
            s.setClaimPending(false)
        }
        if answerFirst { answer() }
        socket.push(FakeLink.welcome())
        await settle()
        if !answerFirst { answer() }
        await settle()
        return (s, sink, log, socket)
    }

    /// The ping that every return sends at its WELCOME proves it, with no other one.
    func testTheArrivalsPongShowsThatAnAnsweredResizeChangedNoSize() async {
        let link = FakeLink()
        let (s, _, log, socket) = await resizedInPlace(link, answerFirst: true)
        XCTAssertTrue(s.awaitsRedraw)
        // The stream's own word comes behind the WELCOME, and the pong behind that.
        socket.push(Wire.resize(cols: 80, rows: 24, owner: "client:test"))
        socket.pong()
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down, "the stream shows that no size changed")
        let sent = await eventually { link.written == ["k"] }
        XCTAssertTrue(sent)
        XCTAssertEqual(socket.pings, 1)
        XCTAssertTrue(log.asked.contains(s.fence.timing.resizeQuiet))
    }

    /// Nothing is asked for it: the redraw has its 700 ms.
    func testAnArrivalAskedForBeforeTheResizesAnswerDoesNotEndTheWait() async {
        let link = FakeLink()
        let (s, _, log, socket) = await resizedInPlace(link, answerFirst: false)
        XCTAssertEqual(socket.waitingPings, 1)
        socket.pong()
        await settle()
        XCTAssertEqual(socket.pings, 1)
        XCTAssertTrue(s.isFenced)
        XCTAssertTrue(s.awaitsRedraw)
        log.release(s.fence.timing.redrawStart)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
    }

    /// The layout moves while the arrival's ping is out. The later resize is answered on the control connection, and
    /// its size and redraw are still on their way.
    func testThePongBehindAnEarlierResizeDoesNotEndTheWaitForALaterOne() async {
        for answered in [true, false] {
            let link = FakeLink()
            let (s, _, _, socket) = await resizedInPlace(link, answerFirst: true)
            s.setClaimPending(true)
            func answer() {
                s.resizedBehindFence(cols: 100, rows: 30)
                s.setClaimPending(false)
            }
            if answered { answer() }
            while socket.waitingPings > 0 { socket.pong() }
            await settle()
            if !answered { answer() }
            await settle()
            XCTAssertTrue(s.isFenced, "answered: \(answered)")
            XCTAssertTrue(s.awaitsRedraw, "answered: \(answered)")
            XCTAssertEqual(link.written, [])
            socket.push(Wire.resize(cols: 100, rows: 30, owner: "client:test"))
            socket.push(Array("\u{1b}[2Jredrawn\r\n> ".utf8))
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down)
            s.stop()
        }
    }

    /// A file viewer draws anew for a resize to the size it has.
    func testAPaneThatIsNoShellIsWaitedFor() async {
        let link = FakeLink()
        let (s, _, _, socket) = await resizedInPlace(link, answerFirst: true, creator: "com.example.viewer")
        while socket.waitingPings > 0 { socket.pong() }
        await settle()
        XCTAssertTrue(s.isFenced)
        XCTAssertTrue(s.awaitsRedraw)
    }

    /// The snapshot that was under way as the pane parked brings another size than the stream last said.
    func testASnapshotUnderWayOverAParkMayHaveChangedTheSize() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        sink.screenItHeld = true
        log.held.formUnion([s.fence.timing.redrawStart, s.fence.timing.redrawCap])
        s.restart()
        let fresh = await eventually { link.sockets.count == 2 && s.isLive }
        XCTAssertTrue(fresh)
        link.sockets[1].push(Snapshots.envelope)
        await settle()
        s.park()
        link.plans = [.silent]
        s.unpark()
        s.setClaimPending(true)
        let resumed = await eventually { link.sockets.count == 3 && link.sockets[2].isResume }
        XCTAssertTrue(resumed)
        let socket = link.sockets[2]
        socket.pingPlan = .held
        s.resizedBehindFence(cols: 80, rows: 24)
        s.setClaimPending(false)
        socket.push(FakeLink.welcome())
        socket.push(Snapshots.record(tag: 5) + Snapshots.record(tag: 6) + Wire.resize(cols: 80, rows: 24, owner: "client:test"))
        await settle()
        while socket.waitingPings > 0 { socket.pong() }
        await settle()
        XCTAssertTrue(s.isFenced)
        XCTAssertTrue(s.awaitsRedraw)
    }

    /// Left while the program still lays out its redraw, and back at once: the size is the same by now, and the redraw
    /// is still to come.
    func testARedrawThatWasAwaitedAsThePaneParkedIsAwaitedOnItsReturn() async {
        let link = FakeLink()
        let (s, _, _, first) = await resizedInPlace(link, answerFirst: true)
        first.push(Wire.resize(cols: 60, rows: 40, owner: "client:test"))
        await settle()
        XCTAssertTrue(s.awaitsRedraw)
        s.park()
        link.plans = [.silent]
        s.unpark()
        s.setClaimPending(true)
        let resumed = await eventually { link.sockets.count == 3 && link.sockets[2].isResume }
        XCTAssertTrue(resumed)
        let socket = link.sockets[2]
        socket.pingPlan = .held
        s.resizedBehindFence(cols: 60, rows: 40)
        s.setClaimPending(false)
        socket.push(FakeLink.welcome())
        await settle()
        while socket.waitingPings > 0 { socket.pong() }
        await settle()
        XCTAssertTrue(s.isFenced)
        XCTAssertTrue(s.awaitsRedraw)
    }

    /// Left while its screen loads anew, with the claim's answer in before or after, and back at once. The size fits, so
    /// nothing is claimed, and the fresh snapshot says that same size.
    func testAReturnWithNoClaimWaitsForTheRedrawUntilTheSameMoment() async {
        for (passed, answeredParked) in [(false, false), (true, false), (false, true), (true, true)] {
            let link = FakeLink()
            let (s, sink, log) = await current(link)
            sink.screenItHeld = true
            let start = s.fence.timing.redrawStart
            log.held.formUnion([start, s.fence.timing.redrawCap])
            s.control.measureForTesting(0.3)
            s.restart()
            let fresh = await eventually { link.sockets.count == 2 && s.isLive }
            XCTAssertTrue(fresh)
            link.sockets[1].push(Snapshots.envelope)
            s.setClaimPending(true)
            if !answeredParked { s.resizedBehindFence(cols: 80, rows: 24) }
            s.setClaimPending(false)
            await settle()
            XCTAssertEqual(s.awaitsRedraw, !answeredParked)
            s.park()
            if answeredParked { s.resizedBehindFence(cols: 80, rows: 24) }
            await settle()
            if passed { log.release(start) }
            await settle()
            s.unpark()
            let again = await eventually { link.sockets.count == 3 && link.sockets[2].isHello && s.isLive }
            XCTAssertTrue(again)
            XCTAssertEqual(s.awaitsRedraw, !passed, "answered parked: \(answeredParked)")
            s.send(text: "k")
            link.sockets[2].push(Wire.opening)
            await settle()
            if !passed {
                XCTAssertTrue(s.isFenced)
                XCTAssertEqual(link.written, [])
                log.release(start)
            }
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down, "passed: \(passed), answered parked: \(answeredParked)")
            XCTAssertEqual(log.asked.filter { $0 == start }.count, 1, "the same 700 ms")
            s.stop()
        }
    }

    /// A RESUME says every size there was, so its pong ends the wait here too.
    func testAResizeAnsweredInTheParkThatChangedNoSizeHoldsNoReturn() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        sink.screenItHeld = true
        log.held.formUnion([s.fence.timing.redrawStart, s.fence.timing.redrawCap])
        s.setClaimPending(true)
        s.setClaimPending(false)
        s.park()
        s.resizedBehindFence(cols: 80, rows: 24)
        link.plans = [.silent]
        s.unpark()
        let resumed = await eventually { link.sockets.count == 2 && link.sockets[1].isResume }
        XCTAssertTrue(resumed)
        s.send(text: "k")
        link.sockets[1].push(FakeLink.welcome())
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        XCTAssertEqual(link.written, ["k"])
    }

    /// A resize's size and the start of its redraw came behind a fence, and the pane parked before the resize was
    /// answered. Nothing more comes on the return. A redraw for another size, or one that ended with its fence, was not
    /// the answered resize's.
    func testAResizeAnsweredInTheParkIsWaitedForUnlessItsRedrawHadBegun() async {
        for (cols, rows, lowered) in [(60, 40, false), (100, 30, false), (60, 40, true)] {
            let link = FakeLink(), what = "\(cols)x\(rows), lowered: \(lowered)"
            let (s, sink, log) = await current(link)
            sink.screenItHeld = true
            let start = s.fence.timing.redrawStart
            log.held.formUnion([start, s.fence.timing.redrawCap])
            s.setClaimPending(true)
            let first = await dropAndWaitForResume(link, s)
            first.pingPlan = .held
            first.push(FakeLink.welcome())
            first.push(Wire.resize(cols: 60, rows: 40, owner: "client:test"))
            first.push(Array("redrawn".utf8))
            await settle()
            s.setClaimPending(false)
            if lowered {
                while first.waitingPings > 0 { first.pong() }
                let down = await eventually { !s.isFenced }
                XCTAssertTrue(down, what)
            }
            XCTAssertEqual(s.isFenced, !lowered, what)
            s.park()
            s.resizedBehindFence(cols: cols, rows: rows)
            link.plans = [.silent]
            s.unpark()
            let resumed = await eventually { link.sockets.count == 3 && link.sockets[2].isResume }
            XCTAssertTrue(resumed, what)
            let socket = link.sockets[2], begun = cols == 60 && !lowered
            XCTAssertEqual(s.awaitsRedraw, !begun, what)
            if !begun { socket.pingPlan = .held }
            socket.push(FakeLink.welcome())
            await settle()
            if !begun {
                XCTAssertTrue(s.isFenced, what)
                log.release(start)
                while socket.waitingPings > 0 { socket.pong() }
            }
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down, what)
            s.stop()
        }
    }

    /// A pane that opens holds nothing still, also where its resize was answered before it came back.
    func testAResizeAnsweredWithNoFenceIsWaitedForOnlyOverAScreen() {
        for screen in [false, true] {
            let fence = CatchUpFence()
            fence.expectRedraw()
            XCTAssertFalse(fence.awaitsRedraw)
            fence.raise(exact: screen)
            XCTAssertEqual(fence.awaitsRedraw, screen)
            fence.reset()
        }
    }

    /// An older server names no owner: its size comes as the 700 ms of the resize's answer are over, or with the
    /// redraw of an earlier size in the replay before it. The program still has its time from the size on.
    func testASizeWithNoOwnerStartsTheWaitForTheRedrawAnew() async {
        func size(_ cols: Int) -> [UInt8] { Wire.message("{\"type\":\"resize\",\"cols\":\(cols),\"rows\":40}") }
        for replayed in [true, false] {
            let link = FakeLink()
            let (s, _, log, socket) = await resizedInPlace(link, answerFirst: true)
            let start = s.fence.timing.redrawStart
            if replayed { socket.push(Array("from before".utf8)) } else { log.release(start) }
            await settle()
            socket.push(size(60))
            while socket.waitingPings > 0 { socket.pong() }
            await settle()
            XCTAssertTrue(s.isFenced, "replayed: \(replayed)")
            XCTAssertTrue(s.awaitsRedraw, "replayed: \(replayed)")
            XCTAssertEqual(link.written, [])
            let waits = log.asked.filter { $0 == start }.count
            XCTAssertEqual(waits, 2, "replayed: \(replayed)")
            socket.push(size(60))
            await settle()
            XCTAssertEqual(log.asked.filter { $0 == start }.count, waits, "the same size again is no news")
            log.release(start)
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down)
            s.stop()
        }
    }

    /// The Mac had the pane while it was parked, or the size comes only now: the program redraws.
    func testASizeThatChangedBehindTheFenceStillWaitsForTheRedraw() async {
        for owner in ["client:test", nil] {
            for before in [true, false] {
                let link = FakeLink()
                let (s, _, _, socket) = await resizedInPlace(link, answerFirst: before)
                // The Mac's size and ours again, or one without an owner (an older server).
                socket.push(Wire.resize(cols: 120, rows: 40))
                socket.push(owner.map { Wire.resize(cols: 80, rows: 24, owner: $0) }
                    ?? Wire.message("{\"type\":\"resize\",\"cols\":80,\"rows\":24}"))
                await settle()
                while socket.waitingPings > 0 { socket.pong() }
                try? await Task.sleep(for: s.fence.timing.cap + .milliseconds(50))
                await settle()
                XCTAssertTrue(s.isFenced)
                XCTAssertTrue(s.awaitsRedraw)
                XCTAssertEqual(link.written, [])
                socket.push(Array("\u{1b}[2Jredrawn\r\n> ".utf8))
                let down = await eventually { !s.isFenced }
                XCTAssertTrue(down)
                s.stop()
            }
        }
    }

    /// The program has 700 ms from the size in the stream, also when the arrival or another message comes later.
    func testASilentProgramIsWaitedForOnce() async {
        for arrivesLater in [true, false] {
            let link = FakeLink()
            let (s, _, log, socket) = await resizedInPlace(link, answerFirst: true)
            func arrive() async {
                while socket.waitingPings > 0 { socket.pong() }
                await settle()
            }
            let size = Wire.resize(cols: 60, rows: 40, owner: "client:test")
            socket.push(size)
            await settle()
            if !arrivesLater {
                await arrive()
                // The same size once more: nothing is redrawn for it.
                socket.push(size)
                await settle()
            }
            XCTAssertTrue(s.isFenced)
            log.release(s.fence.timing.redrawStart)
            await settle()
            if arrivesLater {
                XCTAssertTrue(s.isFenced, "what the program wrote may still be on its way")
                await arrive()
            }
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down, "arrives later: \(arrivesLater)")
            s.stop()
        }
    }

    /// The pong overtook the size after all: the long wait is back.
    func testASizeThatComesAfterThePongBringsTheWaitBack() async {
        let link = FakeLink()
        let (s, _, log, socket) = await resizedInPlace(link, answerFirst: true)
        log.held.formUnion([s.fence.timing.quiet, s.fence.timing.resizeQuiet, s.fence.timing.cap])
        while socket.waitingPings > 0 { socket.pong() }
        await settle()
        XCTAssertFalse(s.awaitsRedraw)
        socket.push(Wire.resize(cols: 60, rows: 40, owner: "client:test"))
        await settle()
        XCTAssertTrue(s.isFenced)
        XCTAssertTrue(s.awaitsRedraw)
        log.held.subtract([s.fence.timing.quiet, s.fence.timing.resizeQuiet, s.fence.timing.cap])
        for wait in [s.fence.timing.quiet, s.fence.timing.resizeQuiet, s.fence.timing.cap] { log.release(wait) }
        await settle()
        XCTAssertTrue(s.isFenced, "the shorter waits from before decide nothing")
        socket.push(Array("\u{1b}[2Jredrawn\r\n> ".utf8))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
    }

    func testABusyPaneAtItsSizeComesDownAtTheShortCap() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.fence.timing.cap = .milliseconds(90)
        log.real.insert(.milliseconds(90))
        log.held.formUnion([s.fence.timing.redrawStart, s.fence.timing.redrawCap, s.fence.timing.quiet, s.fence.timing.resizeQuiet])
        s.setClaimPending(true)
        let socket = await dropAndWaitForResume(link, s)
        s.resizedBehindFence(cols: 80, rows: 24)
        s.setClaimPending(false)
        socket.push(FakeLink.welcome())
        socket.push(Array("y\n".utf8))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down, "nothing but the redraw's cap of 2.5 s would end it")
    }

    func testAResizeTheStreamCantShowWaitsForTheRedrawToo() async {
        // A fresh stream's snapshot already has the new size: no echo says it changed, and the
        // program's redraw comes after the snapshot. The claim's answer says so.
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        sink.screenItHeld = true
        log.held.formUnion([s.fence.timing.redrawStart, s.fence.timing.redrawCap])
        s.setClaimPending(true)
        link.plans = [.reject(0x01)]
        link.sockets[0].drop()
        let fresh = await eventually { link.sockets.count == 3 && s.isLive }
        XCTAssertTrue(fresh)
        let socket = link.sockets[2]
        s.send(text: "k")
        socket.push(Wire.opening)
        await settle()
        s.resizedBehindFence(cols: 60, rows: 40)
        s.setClaimPending(false)
        await settle()
        XCTAssertTrue(s.isFenced)
        XCTAssertTrue(s.awaitsRedraw)
        socket.push(Array("\u{1b}[2Jredrawn\r\n> ".utf8))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        let sent = await eventually { link.written == ["k"] }
        XCTAssertTrue(sent)
        XCTAssertFalse(s.awaitsRedraw)
    }

    func testARedrawThatNeverGoesQuietComesDownAtItsCap() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        sink.screenItHeld = true
        s.fence.timing.redrawCap = .milliseconds(90)
        log.real.insert(.milliseconds(90))
        log.held.insert(s.fence.timing.redrawStart)
        s.setClaimPending(true)
        let socket = await dropAndWaitForResume(link, s)
        socket.push(FakeLink.welcome())
        socket.push(Wire.resize(cols: 60, rows: 40, owner: "client:test"))
        await settle()
        s.setClaimPending(false)
        // Output every 10 ms: the redraw's quiet never holds.
        let flood = Task { @MainActor in
            for _ in 0..<100 {
                socket.push(Array("y\n".utf8))
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        let down = await eventually { !s.isFenced }
        flood.cancel()
        XCTAssertTrue(down, "a busy pane can still be typed into")
    }

    func testAPaneThatOpensDoesNotWaitForARedraw() async {
        let link = FakeLink()
        let (s, _, log) = stream(link)
        log.held.formUnion([s.fence.timing.redrawStart, s.fence.timing.redrawCap])
        s.setClaimPending(true)
        s.start()
        let has = await eventually { !link.sockets.isEmpty }
        XCTAssertTrue(has)
        link.sockets.last?.push(Wire.opening)
        link.sockets.last?.push(Wire.resize(cols: 60, rows: 40, owner: "client:test"))
        await settle()
        s.resizedBehindFence(cols: 60, rows: 40)
        s.setClaimPending(false)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down, "nothing was on show to keep still, and no key is held")
        XCTAssertFalse(log.asked.contains(s.fence.timing.redrawStart))
    }

    // MARK: Hazard 9: a refused resume

    func testARefusedResumeStartsFreshAndKeepsTheFenceUp() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        // The held keys' life does not run out here, however slow the machine.
        log.held = [typedLife]
        defer { log.release(typedLife) }
        link.plans = [.reject(0x01)]
        link.sockets[0].drop()
        _ = await eventually { s.isFenced }
        s.send(text: "typed at the old screen")
        let fresh = await eventually { link.sockets.count == 3 && link.sockets[2].isHello && sink.statuses.last == .live }
        XCTAssertTrue(fresh)
        await settle()
        XCTAssertTrue(s.isFenced, "up from the drop until the new snapshot")
        XCTAssertEqual(sink.fence, [true, false, true])
        await catchUp(s, link)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [message])
    }

    func testALeftOutResumeStartsFreshKeepsTheFenceUpAndSendsNoKeyTypedAtTheOldScreen() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        // The held keys' life does not run out here, however slow the machine.
        log.held = [typedLife]
        defer { log.release(typedLife) }
        link.disconnect()
        link.sockets[0].drop()
        _ = await eventually { s.waitingForControl }
        XCTAssertTrue(s.isFenced)
        XCTAssertTrue(s.send(text: "typed at the old screen"))
        // The new welcome started a new client: no RESUME, a fresh start at once.
        link.clientGeneration += 1
        link.connect()
        let fresh = await eventually { link.sockets.count == 2 && sink.statuses.last == .live }
        XCTAssertTrue(fresh)
        XCTAssertTrue(link.sockets[1].isHello)
        await settle()
        XCTAssertTrue(s.isFenced, "up from the drop until the new snapshot has arrived")
        XCTAssertEqual(link.written, [], "held, not sent")
        XCTAssertEqual(sink.fence, [true, false, true], "one fence, never down in between")
        // The whole screen comes again, as a snapshot, and only then is the pane current.
        await catchUp(s, link)
        await settle()
        XCTAssertEqual(link.written, [], "keys typed at the old screen never reach the new one")
        XCTAssertEqual(notices, [waiting])
        XCTAssertTrue(s.send(text: "after"))
        let sent = await eventually { link.written == ["after"] }
        XCTAssertTrue(sent)
    }

    /// The same return with the ticket refused once: the socket opened beside that ticket is
    /// kept through the wait for the attach and takes the HELLO (`EarlySocket`). The fence
    /// holds all the way, and nothing typed or sent before goes out.
    func testAFreshStartOnItsEarlySocketKeepsTheFenceUpAndSendsNothingAgain() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        log.held = [typedLife, TerminalStream.attachWaitCap]
        defer {
            log.release(typedLife)
            log.release(TerminalStream.attachWaitCap)
            log.releaseEarly()
        }
        link.held = [Self.write]
        s.send(text: "left before")
        _ = await eventually { link.waitingCount == 1 }
        link.disconnect()
        link.sockets[0].drop()
        _ = await eventually { s.waitingForControl }
        link.held = []
        XCTAssertTrue(s.send(text: "typed at the old screen"))
        link.clientGeneration += 1
        link.failures["data.connect"] = [RexError(code: "conflict", message: "stream is not attached to session", status: 409)]
        link.connect()
        let waits = await eventually { link.attachWaits.waiting == 1 }
        XCTAssertTrue(waits)
        XCTAssertEqual(link.sockets.count, 2, "the early socket, kept")
        XCTAssertTrue(s.isFenced)
        link.attachWaits.attach(["session:test"])
        let fresh = await eventually { sink.statuses.last == .live }
        XCTAssertTrue(fresh)
        XCTAssertEqual(link.sockets.count, 2, "no other socket")
        XCTAssertTrue(link.sockets[1].isHello)
        await settle()
        XCTAssertTrue(s.isFenced, "up until the new snapshot has arrived")
        XCTAssertEqual(sink.fence, [true, false, true], "one fence, never down in between")
        await catchUp(s, link)
        await settle()
        XCTAssertEqual(link.written, ["left before"], "once, as it left; what was typed at the old screen is never sent")
    }

    func testInputThatLeftBeforeTheClientWasLostIsNeverSentAgain() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        // A write is out when the connection goes: nobody knows whether the server ran it.
        link.held = [Self.write]
        s.send(text: "rm x\r")
        _ = await eventually { link.waitingCount == 1 }
        link.disconnect()
        link.sockets[0].drop()
        _ = await eventually { s.waitingForControl }
        link.held = []
        link.clientGeneration += 1
        link.connect()
        let fresh = await eventually { link.sockets.count == 2 && link.sockets[1].isHello }
        XCTAssertTrue(fresh)
        await catchUp(s, link)
        await settle()
        XCTAssertEqual(link.written, ["rm x\r"], "once, as it left: the fresh start resends nothing")
    }

    // MARK: Hazard 10: the fence can't stick

    func testABusyPaneComesDownAtTheCap() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        s.fence.timing.cap = .milliseconds(80)
        log.real = [.milliseconds(80), .milliseconds(40)]
        let socket = await dropAndWaitForResume(link, s)
        socket.push(FakeLink.welcome())
        // Output every 10 ms: never 40 ms of quiet.
        let flood = Task { @MainActor in
            for _ in 0..<60 {
                socket.push(Array("y\n".utf8))
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        let start = ContinuousClock.now
        let down = await eventually { !s.isFenced }
        let took = ContinuousClock.now - start
        flood.cancel()
        XCTAssertTrue(down)
        XCTAssertLessThan(took, .milliseconds(500))
        XCTAssertGreaterThanOrEqual(took, .milliseconds(60))
    }

    func testAFlappingLinkEndsWithTheFenceDown() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        // Five drops in a row, each resumed, with a key typed in each gap.
        for i in 0..<5 {
            let socket = await dropAndWaitForResume(link, s)
            s.send(text: "\(i)")
            socket.push(FakeLink.welcome())
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down, "drop \(i)")
        }
        _ = await eventually { link.written.count == 5 }
        XCTAssertEqual(link.written, ["0", "1", "2", "3", "4"])
        XCTAssertEqual(notices, [])
    }

    func testADropBeforeTheResumeArrivesKeepsOneFence() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        let first = await dropAndWaitForResume(link, s)
        s.send(text: "a")
        // The RESUME's socket dies before its WELCOME: a fresh start follows.
        first.drop()
        let fresh = await eventually { link.sockets.count == 3 }
        XCTAssertTrue(fresh)
        XCTAssertEqual(sink.fence, [true, false, true], "still the same fence")
        await catchUp(s, link)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [message])
    }

    // MARK: Hazard 11: never annoying

    func testAtMostOneNoticePerFence() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        // The sink is slow to parse, so the fence stays up while the rest is typed.
        sink.parsesLate = true
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "a")
        socket.push(FakeLink.welcome())
        socket.push(Array("out".utf8))
        _ = await eventually { self.notices.count == 1 }
        XCTAssertTrue(s.isFenced)
        s.send(text: "b")
        s.perform(action: "pane.clear", args: nil) { _ in }
        s.forward(key: ["key": "F5"])
        s.noteFenceDrop()
        socket.push(Array("more".utf8))
        _ = await eventually { sink.fed == 7 }
        await settle()
        sink.parsesLate = false
        sink.finishParsing()
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(notices, [message])
        XCTAssertEqual(link.inputTrace, [])
    }

    func testNoNoticeWhenNothingWasTyped() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        let socket = await dropAndWaitForResume(link, s)
        socket.push(FakeLink.welcome())
        socket.push(Array("a lot changed".utf8))
        socket.push(Wire.resize(cols: 90, rows: 20))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(notices, [])
    }

    func testEachFenceMayTellOnce() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        for _ in 0..<2 {
            let socket = await dropAndWaitForResume(link, s)
            s.send(text: "a")
            socket.push(FakeLink.welcome())
            socket.push(Array("out".utf8))
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down)
        }
        XCTAssertEqual(notices, [message, message])
    }

    // MARK: Around it

    func testWorkWaitsForTheCurrentScreen() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        var ran = 0
        s.whenCurrent { ran += 1 }
        XCTAssertEqual(ran, 1, "at once when the fence is down")
        let socket = await dropAndWaitForResume(link, s)
        s.whenCurrent { ran += 1 }
        await settle()
        XCTAssertEqual(ran, 1)
        socket.push(FakeLink.welcome())
        let done = await eventually { ran == 2 }
        XCTAssertTrue(done)
    }

    func testStopDropsWaitingWorkAndHeldKeysAndSaysSo() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        _ = await dropAndWaitForResume(link, s)
        var ran = false
        s.send(text: "a")
        s.whenCurrent { ran = true }
        s.stop()
        XCTAssertFalse(s.isFenced)
        XCTAssertEqual(sink.fence.last, false)
        await settle()
        XCTAssertFalse(ran)
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [waiting])
    }

    func testAClosedPaneDropsHeldKeysAndSaysSo() async {
        let link = FakeLink()
        let (s, sink, _) = await current(link)
        sink.parsesLate = true
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "a")
        socket.push(FakeLink.welcome())
        _ = await eventually { sink.statuses.last == .live }
        // Before the fence comes down, the server says the pane closed.
        socket.drop(code: 4000)
        _ = await eventually { sink.statuses.last == .ended("pane closed") }
        sink.finishParsing()
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [message])
        XCTAssertFalse(s.isFenced)
    }

    // MARK: Arrival, the quiet wait and the two notices

    func testAWakeOrAReturnInTheMiddleOfASnapshotSendsNothingBeforeItsEnd() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        // The held key's life does not run out in this test, however slow the machine: what
        // drops the key here is the snapshot.
        log.held = [typedLife]
        defer { log.release(typedLife) }
        s.restart()
        let live = await eventually { link.sockets.count == 2 && sink.statuses.last == .live }
        XCTAssertTrue(live, "the fresh stream is open and its snapshot has not come")
        XCTAssertTrue(s.isFenced)
        s.send(text: "x")
        // The socket answers the wake's ping, and the pane comes back on screen: neither says
        // that the screen is the program's.
        s.wake()
        s.returned()
        await settle()
        await settle()
        XCTAssertTrue(s.isFenced, "the snapshot has not ended")
        XCTAssertEqual(link.written, [], "no key before `end`")
        link.sockets[1].push(Wire.opening)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [], "typed at the old screen: the snapshot replaced it")
        XCTAssertEqual(notices, [message])
    }

    func testAQuietWaitLeftFromAnOlderFenceDoesNotStandInForTheNext() async {
        let fence = CatchUpFence()
        var sleepers: [(time: Duration, wake: CheckedContinuation<Void, Never>)] = []
        fence.sleep = { time in await withCheckedContinuation { sleepers.append((time, $0)) } }
        let quiet = fence.timing.quiet
        fence.raise(exact: true)
        fence.arrived()
        let first = await eventually { sleepers.filter { $0.time == quiet }.count == 1 }
        XCTAssertTrue(first)
        // The stream parks while that wait sleeps, and comes back: another fence.
        fence.reset()
        fence.raise(exact: true)
        fence.arrived()
        let second = await eventually { sleepers.filter { $0.time == quiet }.count == 2 }
        XCTAssertTrue(second, "the new fence has a quiet wait of its own")
        // The old wait wakes late and changes nothing; the new one lowers the fence, with no cap.
        let waits = sleepers.filter { $0.time == quiet }
        waits[0].wake.resume()
        await settle()
        XCTAssertTrue(fence.isUp)
        waits[1].wake.resume()
        let down = await eventually { !fence.isUp }
        XCTAssertTrue(down)
        for s in sleepers where s.time != quiet { s.wake.resume() }
    }

    func testKeysThatExpiredOrHadNoScreenAreSaidToBeWaitingNotChanged() async {
        let link = FakeLink()
        let (s, _, _) = stream(link)
        var calm: [TerminalStream.Notice] = []
        s.onFenceNotice = { calm.append($0) }
        s.start()
        s.send(text: "x")
        XCTAssertEqual(calm, [.stillReconnecting], "a pane with no screen yet")
        await catchUp(s, link)
        // Output during a catch-up: the other text.
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "y")
        socket.push(FakeLink.welcome())
        socket.push(Array("out".utf8))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        XCTAssertEqual(calm, [.stillReconnecting, .paneChanged])
        XCTAssertEqual(notices, [], "not through the failure notice when the app gave a calm one")
        XCTAssertEqual(link.written, [])
    }

    /// Each key dropped after the loss was told says so to the app, which knows when its notice went. A key
    /// that waits, or that is lost first, doesn't.
    func testEveryKeyDroppedAfterTheLossWasToldSaysSo() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        log.held = [typedLife]
        defer { log.release(typedLife) }
        var told: [TerminalStream.Notice] = [], again: [TerminalStream.Notice] = []
        s.onFenceNotice = { told.append($0) }
        s.onStillDropping = { again.append($0) }
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "a")
        XCTAssertEqual(again, [], "it waits")
        await settle()
        log.release(typedLife)
        let dropped = await eventually { told == [.stillReconnecting] }
        XCTAssertTrue(dropped, "\(told)")
        XCTAssertEqual(again, [])
        s.send(text: "b")
        s.send(text: "c")
        XCTAssertEqual(again, [.stillReconnecting, .stillReconnecting])
        XCTAssertEqual(told, [.stillReconnecting])
        socket.push(FakeLink.welcome())
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        s.send(text: "d")
        let written = await eventually { link.written == ["d"] }
        XCTAssertTrue(written, "nothing dropped goes later")
        XCTAssertEqual(again.count, 2)
    }

    /// A message held by the fence hears what became of it: dropped, or written.
    func testAHeldMessageSaysWhatBecameOfIt() async {
        let link = FakeLink()
        let (s, _, _) = stream(link)
        var ends: [TerminalStream.Delivery] = []
        let say: @MainActor (TerminalStream.Delivery) -> Void = { ends.append($0) }
        s.start()
        s.send(Array("early".utf8), thenAlone: [0x0d], ended: say)
        XCTAssertEqual(ends, [.unsent], "a pane with no screen yet: dropped at once")
        await catchUp(s, link)
        // Output during the catch-up: another screen.
        var socket = await dropAndWaitForResume(link, s)
        s.send(Array("stale".utf8), thenAlone: [0x0d], ended: say)
        XCTAssertEqual(ends, [.unsent])
        socket.push(FakeLink.welcome())
        socket.push(Array("out".utf8))
        _ = await eventually { !s.isFenced }
        XCTAssertEqual(ends, [.unsent, .unsent])
        // The same screen: it goes, and says so once it was written.
        socket = await dropAndWaitForResume(link, s)
        s.send(Array("held".utf8), thenAlone: [0x0d], ended: say)
        socket.push(FakeLink.welcome())
        let written = await eventually { ends.count == 3 }
        XCTAssertTrue(written)
        XCTAssertEqual(ends.last, .delivered)
        XCTAssertEqual(link.written, ["held", "\r"])
        // The same screen, but its sender no longer wants it sent as the fence opens.
        socket = await dropAndWaitForResume(link, s)
        s.send(Array("other".utf8), thenAlone: [0x0d], still: { false }, ended: say)
        XCTAssertEqual(ends.count, 3, "asked when it would leave")
        socket.push(FakeLink.welcome())
        let refused = await eventually { ends.count == 4 }
        XCTAssertTrue(refused)
        XCTAssertEqual(ends.last, .unsent)
        XCTAssertEqual(link.written, ["held", "\r"])
    }

    /// The fence let it through and it left, then the connection broke before the answer: Rex
    /// may have run it, so it is not unsent.
    func testAHeldMessageWhoseAnswerWasLostIsUnknown() async {
        let link = FakeLink()
        let (s, _, _) = stream(link)
        var ends: [TerminalStream.Delivery] = []
        s.start()
        await catchUp(s, link)
        let socket = await dropAndWaitForResume(link, s)
        s.send(Array("held".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
        link.held = ["com.superlogical.terminal.write"]
        socket.push(FakeLink.welcome())
        _ = await eventually { link.waitingCount == 1 }
        link.held = []
        link.disconnect()
        let told = await eventually { ends == [.unknown] }
        XCTAssertTrue(told, "\(ends)")
        XCTAssertEqual(link.written, ["held"])
    }

    /// "ls" is out as the fence goes up and holds its Return. Nobody knows whether "ls" arrived,
    /// so the Return doesn't go alone.
    func testAHeldReturnGoesWithTheWriteWhoseAnswerWasLost() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        var dropped = 0
        s.onInputDropped = { dropped += 1 }
        link.held = [Self.write]
        s.send(text: "ls")
        _ = await eventually { link.waitingCount == 1 }
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "\r")
        link.held = []
        link.fail(RexError.local("connection lost"))
        let told = await eventually { !self.notices.isEmpty }
        XCTAssertTrue(told)
        socket.push(FakeLink.welcome())
        _ = await eventually { !s.isFenced }
        await settle()
        XCTAssertEqual(link.written, ["ls"])
        XCTAssertEqual(notices, [.inputLost], "told once")
        XCTAssertGreaterThan(dropped, 0)
        // What is typed at the current screen goes as usual.
        s.send(text: "y")
        XCTAssertEqual(link.written, ["ls", "y"])
    }

    /// A message's text arrived behind the fence, and as the fence comes down its Return is no longer
    /// wanted. The Return the fence held would submit the text all the same: it goes too.
    func testAHeldReturnGoesWithTheMessageThatEndsAsTheFenceComesDown() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        let wanted = Flag()
        var ends: [TerminalStream.Delivery] = [], dropped = 0
        s.onInputDropped = { dropped += 1 }
        link.held = [Self.write]
        s.send(Array("message".utf8), thenAlone: [0x0d], still: { wanted.isUp }, ended: { ends.append($0) })
        _ = await eventually { link.waitingCount == 1 }
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "\r")
        link.held = []
        link.release()
        await settle()
        wanted.isUp = false
        socket.push(FakeLink.welcome())
        let ended = await eventually { ends == [.partial] && !s.isFenced }
        XCTAssertTrue(ended, "\(ends)")
        await settle()
        XCTAssertEqual(link.written, ["message"])
        XCTAssertGreaterThan(dropped, 0)
        s.send(text: "y")
        XCTAssertEqual(link.written, ["message", "y"])
    }

    /// The same with a paste held behind the message: the paste says that it never left, and the
    /// message says last that a part of it arrived.
    func testAMessageThatEndsAsTheFenceComesDownSaysSoAfterTheHeldPaste() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        let wanted = Flag()
        var ends: [String] = []
        link.held = [Self.write]
        s.send(Array("message".utf8), thenAlone: [0x0d], still: { wanted.isUp }, ended: { ends.append("message \($0)") })
        _ = await eventually { link.waitingCount == 1 }
        let socket = await dropAndWaitForResume(link, s)
        s.send(Array("paste".utf8), thenAlone: [], ended: { ends.append("paste \($0)") })
        link.held = []
        link.release()
        await settle()
        wanted.isUp = false
        socket.push(FakeLink.welcome())
        let ended = await eventually { ends.count == 2 && !s.isFenced }
        XCTAssertTrue(ended, "\(ends)")
        XCTAssertEqual(ends, ["paste unsent", "message partial"])
        await settle()
        XCTAssertEqual(link.written, ["message"])
        s.send(text: "y")
        XCTAssertEqual(link.written, ["message", "y"])
    }

    /// A paste that was asked about waits behind a write as the socket drops, and Return is typed
    /// behind the fence. The screen comes back the same, but the paste was for the moment before:
    /// the Return doesn't go to the line without it.
    func testAHeldReturnGoesWithThePasteThatNeverLeft() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        var ends: [TerminalStream.Delivery] = []
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        let stamp = s.inputStamp
        s.send(Array("paste".utf8), thenAlone: [], still: { s.inputStamp == stamp }, ended: { ends.append($0) })
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "\r")
        link.held = []
        link.release()
        await settle()
        let before = s.inputStamp
        socket.push(FakeLink.welcome())
        let ended = await eventually { ends == [.unsent] && !s.isFenced }
        XCTAssertTrue(ended, "\(ends)")
        await settle()
        XCTAssertEqual(link.written, ["a"])
        XCTAssertTrue(s.inputStamp.lostInput(since: before))
        s.send(text: "y")
        XCTAssertEqual(link.written, ["a", "y"])
    }

    /// The text of a message arrived and the fence drops its Return over another screen. Whoever
    /// looked at the pane in between (the watch) sees that its line is no longer the one it read.
    func testAReturnTheFenceDropsBehindItsMessageCountsAsLost() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        var ends: [TerminalStream.Delivery] = []
        link.held = [Self.write]
        s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
        _ = await eventually { link.waitingCount == 1 }
        let socket = await dropAndWaitForResume(link, s)
        link.held = []
        link.release()
        await settle()
        let stamp = s.inputStamp, typed = s.control.inputActivity.typed(in: s.blockID)
        socket.push(FakeLink.welcome())
        socket.push(Array("out".utf8))
        let ended = await eventually { ends == [.partial] && !s.isFenced }
        XCTAssertTrue(ended, "\(ends)")
        XCTAssertEqual(link.written, ["message"])
        XCTAssertGreaterThan(s.control.inputActivity.typed(in: s.blockID), typed)
        XCTAssertTrue(s.inputStamp.lostInput(since: stamp))
        XCTAssertEqual(notices, [], "the message says it")
    }

    /// The fence drops a message it held: one that was made behind it is not for the same line.
    func testAMessageTheFenceHeldAndDroppedCountsAsLost() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        var ends: [TerminalStream.Delivery] = []
        _ = await dropAndWaitForResume(link, s)
        s.send(Array("held".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
        let stamp = s.inputStamp
        await settle()
        log.release(typedLife)
        let ended = await eventually { ends == [.unsent] }
        XCTAssertTrue(ended, "\(ends)")
        XCTAssertTrue(s.inputStamp.lostInput(since: stamp))
        XCTAssertEqual(notices, [waiting], "told once")
    }

    /// The screen changes with a message half sent: its Return is dropped, it says so itself, and
    /// the fence doesn't say that nothing was sent.
    func testAMessageTheFenceCutSaysThatAPartArrived() async {
        let link = FakeLink()
        let (s, _, _) = stream(link)
        var ends: [TerminalStream.Delivery] = [], told: [TerminalStream.Notice] = []
        s.onFenceNotice = { told.append($0) }
        s.start()
        await catchUp(s, link)
        link.held = ["com.superlogical.terminal.write"]
        s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
        _ = await eventually { link.waitingCount == 1 }
        let socket = await dropAndWaitForResume(link, s)
        link.release()
        socket.push(FakeLink.welcome())
        socket.push(Array("out".utf8))
        let ended = await eventually { ends == [.partial] }
        XCTAssertTrue(ended, "\(ends)")
        _ = await eventually { !s.isFenced }
        await settle()
        XCTAssertEqual(link.written, ["message"])
        XCTAssertEqual(told, [])
    }

    /// The same with a Return typed before the answer: it would submit the part that arrived.
    func testAReturnTypedBeforeTheAnswerOfACutMessageGoesWithIt() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        var ends: [TerminalStream.Delivery] = []
        link.held = [Self.write]
        s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
        _ = await eventually { link.waitingCount == 1 }
        let socket = await dropAndWaitForResume(link, s)
        socket.push(FakeLink.welcome())
        socket.push(Array("out".utf8))
        await settle()
        XCTAssertTrue(s.isFenced, "nobody knows yet what the part did")
        XCTAssertEqual(ends, [])
        s.send(text: "\r")
        link.held = []
        link.release()
        let ended = await eventually { ends == [.partial] }
        XCTAssertTrue(ended, "\(ends)")
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, ["message"])
        s.send(text: "y")
        XCTAssertEqual(link.written, ["message", "y"])
    }

    /// The report that the pane came to the front is nothing typed: when its answer is lost, what the
    /// fence holds goes over the same screen.
    func testALostFocusReportTakesNoHeldKeysAlong() async {
        for report in ["\u{1b}[I", "\u{1b}[O"] {
            let link = FakeLink()
            let (s, _, _) = await current(link)
            link.held = [Self.write]
            s.send(report: Array(report.utf8))
            _ = await eventually { link.waitingCount == 1 }
            let socket = await dropAndWaitForResume(link, s)
            s.send(text: "x")
            link.held = []
            link.fail(RexError.local("connection lost"))
            await settle()
            s.send(text: "z")
            socket.push(FakeLink.welcome())
            _ = await eventually { !s.isFenced && !s.hasPendingInput }
            await settle()
            XCTAssertEqual(link.written, [report, "xz"])
            XCTAssertEqual(notices, [])
        }
    }

    /// The app leaves with a write out, and the report of it waits. Back, the fence comes down over the
    /// same screen: the old report never goes, as another program may be in front, and one that asks
    /// for reports hears once where its pane is now, behind what was typed before.
    func testAQueuedFocusReportIsSaidAnewAsTheFenceComesDown() async {
        for asks in [false, true] {
            for typed in [false, true] {
                let link = FakeLink()
                let (s, sink, _) = await current(link)
                link.held = [Self.write]
                s.send(text: "a")
                _ = await eventually { link.waitingCount == 1 }
                s.send(report: Array("\u{1b}[O".utf8))
                if typed { s.send(text: "b") }
                if asks { sink.fenceDown = { [weak s] in s?.send(report: Array("\u{1b}[I".utf8)) } }
                let socket = await dropAndWaitForResume(link, s)
                link.held = []
                link.release()
                await settle()
                socket.push(FakeLink.welcome())
                _ = await eventually { !s.isFenced && !s.hasPendingInput }
                await settle()
                XCTAssertEqual(link.written, ["a"] + (typed ? ["b"] : []) + (asks ? ["\u{1b}[I"] : []))
                XCTAssertEqual(notices, [])
            }
        }
    }

    /// The report's turn came, and the fence went up before its write started: it goes no more.
    func testAFocusReportWhoseTurnCameBeforeTheFenceIsNotWritten() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        var left = false
        s.send(report: Array("\u{1b}[O".utf8), left: { left = true })
        s.fence.raise(exact: true)
        _ = await eventually { !s.hasPendingInput }
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertFalse(left)
        XCTAssertEqual(notices, [])
    }

    /// A lost report leaves nothing half typed, so what was typed behind it still goes.
    func testWhatWasTypedBehindALostFocusReportGoes() async {
        for keys in [true, false] {
            let link = FakeLink()
            let (s, _, _) = await current(link)
            notices = []
            var ends: [TerminalStream.Delivery] = []
            link.held = [Self.write]
            s.send(report: Array("\u{1b}[O".utf8))
            _ = await eventually { link.waitingCount == 1 }
            if keys { s.send(text: "ls") } else { s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append($0) }) }
            link.held = []
            link.fail(RexError.local("connection lost"))
            _ = await eventually { !s.hasPendingInput }
            await settle()
            XCTAssertEqual(link.written, ["\u{1b}[O"] + (keys ? ["ls"] : ["message", "\r"]))
            XCTAssertEqual(notices, [])
            XCTAssertEqual(ends, keys ? [] : [.delivered])
        }
    }

    /// Without a fence a report keeps its place among the keys.
    func testAFocusReportKeepsItsPlaceAmongTheKeys() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        s.send(text: "b")
        s.send(report: Array("\u{1b}[O".utf8))
        s.send(text: "c")
        link.held = []
        link.release()
        _ = await eventually { !s.hasPendingInput }
        XCTAssertEqual(link.written.joined(), "ab\u{1b}[Oc")
    }

    /// A paste waits behind that report, and a Return is typed behind the fence. They are one batch: both go
    /// over the same screen, and neither over another.
    func testAPasteBehindALostFocusReportAndItsReturnShareOneFate() async {
        for same in [true, false] {
            notices = []
            let link = FakeLink()
            let (s, sink, _) = await current(link)
            sink.screenItHeld = same
            var ends: [TerminalStream.Delivery] = []
            link.held = [Self.write]
            s.send(report: Array("\u{1b}[I".utf8), left: {})
            _ = await eventually { link.waitingCount == 1 }
            s.send(Array("paste".utf8), thenAlone: [], ended: { ends.append($0) })
            let socket = await dropAndWaitForResume(link, s)
            s.send(text: "\r")
            let stamp = s.inputStamp
            link.held = []
            link.fail(RexError.local("connection lost"))
            await settle()
            XCTAssertEqual(ends, [])
            socket.push(FakeLink.welcome())
            _ = await eventually { !s.isFenced && !s.hasPendingInput }
            await settle()
            XCTAssertEqual(link.written, ["\u{1b}[I"] + (same ? ["paste", "\r"] : []))
            XCTAssertEqual(ends, [same ? .delivered : .unsent])
            XCTAssertEqual(notices, same ? [] : [message])
            XCTAssertEqual(s.inputStamp.lostInput(since: stamp), !same)
        }
    }

    /// The fence drops the Return of a message whose text arrived, and a paste queued behind it: the
    /// message says last that a part arrived, and by then the loss is counted.
    func testAMessageThatHadBegunSaysSoAfterWhatWasDroppedBehindIt() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        var ends: [String] = [], counted: [Bool] = []
        link.held = [Self.write]
        s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append("message \($0)") })
        _ = await eventually { link.waitingCount == 1 }
        let stamp = s.inputStamp
        s.send(Array("paste".utf8), thenAlone: [], ended: {
            ends.append("paste \($0)")
            counted.append(s.inputStamp.lostInput(since: stamp))
        })
        let socket = await dropAndWaitForResume(link, s)
        link.held = []
        link.release()
        await settle()
        socket.push(FakeLink.welcome())
        socket.push(Array("out".utf8))
        let ended = await eventually { ends.count == 2 && !s.isFenced }
        XCTAssertTrue(ended)
        XCTAssertEqual(ends, ["paste unsent", "message partial"])
        XCTAssertEqual(counted, [true])
        XCTAssertEqual(link.written, ["message"])
    }

    /// The pane's tab moves with a key queued and a Return held behind it: neither goes through the new
    /// session, and nor does a Return typed before the new screen is there.
    func testAMoveThatDropsQueuedKeysTakesTheHeldReturnAlong() async {
        for fenced in [true, false] {
            let link = FakeLink()
            let (s, sink, _) = await current(link)
            sink.screenItHeld = true
            notices = []
            link.held = [Self.write]
            s.send(text: "a")
            _ = await eventually { link.waitingCount == 1 }
            s.send(text: "b")
            if fenced {
                _ = await dropAndWaitForResume(link, s)
                s.send(text: "\r")
            }
            let stamp = s.inputStamp, sockets = link.sockets.count
            s.moved(to: "session:other")
            XCTAssertTrue(s.inputStamp.lostInput(since: stamp))
            s.send(text: "\r")
            link.held = []
            link.release()
            let opened = await eventually { link.sockets.count > sockets }
            XCTAssertTrue(opened)
            await catchUp(s, link)
            await settle()
            XCTAssertEqual(link.written, ["a"], "fenced: \(fenced)")
            XCTAssertEqual(notices, [waiting], "told once")
            s.send(text: "y")
            XCTAssertEqual(link.written, ["a", "y"])
        }
    }

    /// The pane's tab moves with a write out: it left, so nothing says that it wasn't sent. A key
    /// held behind it never left, and that is said.
    func testAMoveSaysNothingOfAWriteThatHasLeft() async {
        for held in [false, true] {
            let link = FakeLink()
            let (s, _, _) = await current(link)
            notices = []
            link.held = [Self.write]
            s.send(text: "a")
            _ = await eventually { link.waitingCount == 1 }
            if held {
                _ = await dropAndWaitForResume(link, s)
                s.send(text: "\r")
            }
            let stamp = s.inputStamp
            s.moved(to: "session:other")
            XCTAssertTrue(s.inputStamp.lostInput(since: stamp))
            XCTAssertEqual(notices, held ? [waiting] : [], "held: \(held)")
            link.held = []
            link.release()
            await settle()
            XCTAssertEqual(link.written, ["a"])
        }
    }

    /// The same with a message's text out and its Return queued: only the message says what became of it.
    func testAMoveLeavesItToAMessageThatHadBegun() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        var ends: [TerminalStream.Delivery] = []
        link.held = [Self.write]
        s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
        _ = await eventually { link.waitingCount == 1 }
        s.moved(to: "session:other")
        link.held = []
        link.release()
        let ended = await eventually { !ends.isEmpty }
        XCTAssertTrue(ended)
        XCTAssertEqual(ends, [.partial])
        XCTAssertEqual(notices, [])
        XCTAssertEqual(link.written, ["message"])
    }

    /// A focus report alone waits as the screen changes behind the fence: nobody typed it, so nothing
    /// is said and nothing counts as typed or lost.
    func testAFocusReportTheFenceDropsIsNoInput() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        s.send(report: Array("\u{1b}[I".utf8))
        let socket = await dropAndWaitForResume(link, s)
        link.held = []
        link.release()
        await settle()
        let stamp = s.inputStamp, typed = s.control.inputActivity.typed(in: s.blockID)
        socket.push(FakeLink.welcome())
        socket.push(Array("out".utf8))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, ["a"])
        XCTAssertEqual(notices, [])
        XCTAssertFalse(s.inputStamp.lostInput(since: stamp))
        XCTAssertEqual(s.control.inputActivity.typed(in: s.blockID), typed)
    }

    // MARK: A key that would leave in its own turn (`StreamLink.start`)

    /// Behind the fence no request starts, in the key's turn or later; when the fence comes
    /// down over the same screen the held keys go out once, in order.
    func testNoRequestStartsBehindTheFenceAndHeldKeysGoOutOnce() async {
        let link = FakeLink()
        let (s, _, log) = await current(link)
        log.held = [typedLife]
        defer { log.release(typedLife) }
        s.send(text: "a")
        XCTAssertEqual(link.written, ["a"], "current: the key is with the socket in its own turn")
        _ = await eventually { !s.hasPendingInput }
        let started = link.startedNow
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "l")
        s.send(text: "s")
        XCTAssertEqual(link.written, ["a"], "nothing leaves behind the fence")
        XCTAssertEqual(link.startedNow, started)
        XCTAssertFalse(s.hasPendingInput, "held by the fence, not queued")
        await settle()
        XCTAssertEqual(link.written, ["a"])
        socket.push(FakeLink.welcome())
        let sent = await eventually { link.written.count == 2 && !s.hasPendingInput }
        XCTAssertTrue(sent)
        await settle()
        XCTAssertEqual(link.written, ["a", "ls"])
        XCTAssertEqual(notices, [])
    }

    /// A report made on the screen is dropped behind the fence, as before, and starts nothing.
    func testAReportBehindTheFenceStartsNothing() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        _ = await dropAndWaitForResume(link, s)
        let started = link.startedNow
        XCTAssertFalse(s.send(report: Array("\u{1b}[<0;10;5M".utf8)))
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(link.startedNow, started)
    }

    // MARK: A picture over the screen

    func testAKeyHeldWhenAPictureCoversItsScreenIsDroppedWithOneNotice() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        let socket = await dropAndWaitForResume(link, s)
        s.send(text: "y")
        s.screenCovered()
        XCTAssertEqual(notices, [waiting])
        s.send(text: "\r")
        // Nothing else came: the screen is the one the key was typed at, and still it stays out.
        socket.push(FakeLink.welcome())
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [waiting])
        s.send(text: "after")
        let sent = await eventually { link.written == ["after"] }
        XCTAssertTrue(sent, "the live screen takes keys, and the next fence starts afresh")
    }

    func testAPictureOverAPaneNobodyTypedInSaysNothing() async {
        let link = FakeLink()
        let (s, _, _) = await current(link)
        s.screenCovered()
        XCTAssertTrue(s.send(text: "a"), "without a fence there is nothing to cover")
        _ = await eventually { link.written == ["a"] }
        let socket = await dropAndWaitForResume(link, s)
        s.screenCovered()
        socket.push(FakeLink.welcome())
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        XCTAssertEqual(notices, [])
        // The next fence holds keys again.
        let next = await dropAndWaitForResume(link, s)
        s.send(text: "b")
        next.push(FakeLink.welcome())
        let sent = await eventually { link.written == ["a", "b"] }
        XCTAssertTrue(sent)
        XCTAssertEqual(notices, [])
    }

    func testNothingTypedUnderAPictureIsSentThoughTheScreenComesBackTheSame() async {
        let link = FakeLink()
        let (s, sink, log) = await current(link)
        sink.screenItHeld = true
        log.held.formUnion([s.fence.timing.redrawStart, s.fence.timing.redrawCap])
        defer {
            log.release(s.fence.timing.redrawStart)
            log.release(s.fence.timing.redrawCap)
        }
        s.setClaimPending(true)
        let socket = await dropAndWaitForResume(link, s)
        s.screenCovered()
        // The start of a command under the picture; the rest after a touch took the picture away.
        s.send(text: "rm -rf ")
        s.send(text: "build\r")
        socket.push(FakeLink.welcome())
        socket.push(Wire.resize(cols: 60, rows: 40, owner: "client:test"))
        await settle()
        s.setClaimPending(false)
        await settle()
        XCTAssertTrue(s.isFenced, "the redraw for our resize is still waited for")
        XCTAssertTrue(s.awaitsRedraw)
        socket.push(Array("\u{1b}[2J$ ".utf8))
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices.count, 1)
    }
}
