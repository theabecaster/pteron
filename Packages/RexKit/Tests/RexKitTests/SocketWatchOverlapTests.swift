import XCTest
@testable import RexKit

/// What befalls a pane's data socket while something else is still open about it: a write that is out, a ping
/// without its pong, a paused reader, another reason to ask.
@MainActor
final class SocketWatchOverlapTests: XCTestCase {
    typealias Sink = StreamFenceTests.Sink
    private static let write = "com.superlogical.terminal.write"
    /// As many bytes a second as a phone's plan has left once its data is used up, over a short way.
    private static let thin = LinkShape(oneWay: 0.02, rate: 8192)

    private func typed(_ rig: WeakRig) -> [String] { rig.server.typed.map(\.text) }
    private func socket(_ rig: WeakRig) -> WeakSocket { rig.sockets(of: rig.pane).last! }

    /// At rest on this link, and the first pane's socket then swallows all that the computer sends.
    private func dead(_ shape: LinkShape = .threeG) async -> WeakRig {
        let rig = WeakRig(.sockets, shape)
        await rig.measured()
        socket(rig).flow.down.isStuck = true
        return rig
    }

    /// A live stream with a current screen, whose pongs and waits pass only when the test says so.
    private func current(_ link: FakeLink) async -> (TerminalStream, Sink, SleepLog) {
        let sink = Sink()
        let (s, log) = makeStream(link: link, sink: sink)
        log.held = [typedLife, s.wakeTimeout, s.wakeGrace, longSilence]
        s.start()
        await catchUp(s, link)
        link.sockets[0].pingPlan = .held
        link.onOpen = { $0.pingPlan = .held }
        return (s, sink, log)
    }

    private func end(_ s: TerminalStream, _ log: SleepLog) {
        s.stop()
        for d in log.held { log.release(d) }
    }

    // MARK: A write that is out

    /// A key is out as the pane is asked for another reason. The pong comes before the program has the key, and the
    /// key's answer before what the program then shows: a Return typed meanwhile must not go to that.
    func testNoCheckLetsAReturnPastAWriteThatIsOut() async {
        let reasons: [(String, @MainActor (TerminalStream) -> Void)] = [
            ("a return", { $0.wake() }), ("a late control pong", { $0.controlLate() }),
        ]
        for (name, ask) in reasons {
            let link = FakeLink()
            let (s, sink, log) = await current(link)
            var notices: [TerminalStream.Notice] = []
            s.onFenceNotice = { notices.append($0) }
            sink.screenItHeld = true
            link.held = [Self.write]
            s.send(text: "b")
            ask(s)
            await settle()
            s.send(text: "\r")
            link.sockets[0].pong()
            await settle()
            XCTAssertTrue(s.isFenced, name)
            link.held = []
            link.release()
            await settle()
            sink.screenItHeld = false
            link.sockets[0].push([0x3f])
            await settle()
            if link.sockets[0].waitingPings > 0 { link.sockets[0].pong() }
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down, name)
            await settle()
            XCTAssertEqual(link.written, ["b"], name)
            XCTAssertEqual(notices, [.paneChanged], name)
            end(s, log)
        }
    }

    /// The same where the check after typed text was open already, and the app went away and came back.
    func testAReturnInPlaceOfATypingCheckWaitsForTheWriteToo() async {
        let rig = await dead()
        rig.pane.stream.send(text: "a")
        await rig.clock.advance(by: 6.1)
        let control = rig.transport.controls[0].flow
        control.up.isStuck = true
        rig.pane.stream.send(text: "b")
        await rig.until(5) { !rig.pane.stream.isCurrent }
        rig.pane.stream.send(text: "\r")
        rig.pane.stream.wake()
        socket(rig).flow.down.isStuck = false
        await rig.clock.advance(by: 0.5)
        control.up.isStuck = false
        await rig.until(2, step: 0.01) { typed(rig).count == 2 }
        rig.server.write(3000, in: "block:1")
        await rig.clock.advance(by: 3)
        XCTAssertEqual(typed(rig), ["a", "b"])
        XCTAssertEqual(rig.pane.notices, [.paneChanged])
        XCTAssertEqual(rig.sockets(of: rig.pane).count, 1)
        await rig.stop()
    }

    // MARK: What the watch is wanted for

    /// The first key's pong says nothing of what came after the second key's answer.
    func testAnOlderPongDoesNotEndTheWatchOfANewerKey() async {
        let rig = await dead()
        rig.pane.stream.send(text: "a")
        await rig.clock.advance(by: 4)
        rig.pane.stream.send(text: "b")
        await rig.clock.advance(by: 0.5)
        let down = socket(rig).flow.down, asked = socket(rig).pings.count
        down.isStuck = false
        await rig.until(1, step: 0.001) { socket(rig).pings[asked - 1].pong != nil }
        down.isStuck = true
        XCTAssertNotNil(socket(rig).pings[asked - 1].pong)
        XCTAssertTrue(rig.pane.stream.isCurrent)
        await rig.until(20) { !rig.pane.stream.isCurrent }
        XCTAssertFalse(rig.pane.stream.isCurrent)
        await rig.until(40) { rig.server.resumes == 1 }
        XCTAssertEqual(rig.server.resumes, 1)
        await rig.stop()
    }

    /// A paste of any length that was answered is watched like a key, from its last answer on.
    func testAPasteIntoADeadSocketFindsIt() async {
        for bytes in [2048, 100_000] {
            let rig = await dead()
            rig.pane.stream.send(text: String(repeating: "x", count: bytes))
            await rig.until(20) { typed(rig).joined().count == bytes }
            let t0 = rig.time
            await rig.until(20) { !rig.pane.stream.isCurrent }
            XCTAssertEqual(rig.time - t0, 6, accuracy: 0.7, "\(bytes) bytes")
            await rig.until(40) { rig.sockets(of: rig.pane).count == 2 }
            XCTAssertEqual(rig.time - t0, 23.5, accuracy: 1, "\(bytes) bytes")
            await rig.stop()
        }
    }

    /// A click or a wheel turn is nothing typed.
    func testAReportAsksNothing() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.measured()
        let pings = socket(rig).pings.count
        XCTAssertTrue(rig.pane.stream.send(report: Array("\u{1b}[<0;1;1M".utf8)))
        await rig.clock.advance(by: 30)
        XCTAssertEqual(typed(rig).count, 1)
        XCTAssertEqual(socket(rig).pings.count, pings)
        await rig.stop()
    }

    // MARK: Nothing healthy is cut

    /// A message of 64 KB is under way as the control connection answers at once, and only then a large answer
    /// shares the line with it.
    func testALargeAnswerAfterAFastOneCutsNothing() async {
        let rig = WeakRig(.sockets, Self.thin)
        await rig.measured()
        rig.server.messageBytes = WeakRexServer.mostInAMessage
        rig.server.replyBytes["block_creator.list"] = 24_000
        rig.pane.stream.send(text: "x")
        await rig.clock.advance(by: 2.8)
        rig.server.write(65_536, in: "block:1")
        await rig.clock.advance(by: 3.5)
        Task { _ = try? await rig.control.call("block_creator.list") }
        await rig.clock.advance(by: 30)
        XCTAssertEqual(rig.sockets(of: rig.pane).count, 1)
        XCTAssertEqual(rig.pane.fed, 65_536)
        await rig.stop()
    }

    /// The control connection's pong is late behind a large answer, while the panes' messages take 24 s each.
    func testALateControlPongDoesNotShortenATypedPanesTime() async {
        let rig = WeakRig(.sockets, .weak)
        await rig.measured(panes: 2)
        rig.server.messageBytes = WeakRexServer.mostInAMessage
        rig.pane.stream.send(text: "x")
        await rig.clock.advance(by: 2)
        rig.server.write(65_536, in: "block:1")
        rig.server.write(65_536, in: "block:2")
        await rig.clock.advance(by: 12)
        rig.pane.stream.controlLate()
        XCTAssertFalse(rig.pane.stream.isCurrent)
        await rig.clock.advance(by: 60)
        XCTAssertEqual(rig.sockets(of: rig.pane).count, 1)
        XCTAssertEqual(rig.pane.fed, 65_536)
        XCTAssertTrue(rig.pane.stream.isCurrent)
        await rig.stop()
    }

    /// One pane loads its history while the others' programs write: its first message takes 32 s.
    func testAHistoryBesideOutputIsNeverCut() async {
        let rig = WeakRig(.sockets, .weak)
        await rig.measured(panes: 4)
        rig.server.messageBytes = WeakRexServer.mostInAMessage
        for i in 2...4 { rig.server.write(600_000, in: "block:\(i)") }
        rig.server.snapshotBytes = 120_000
        rig.pane.stream.restart()
        await rig.until(300, step: 1) { rig.pane.snapshotEnds.count == 2 }
        XCTAssertEqual(rig.pane.snapshotEnds.count, 2)
        XCTAssertEqual(rig.sockets(of: rig.pane).count, 2)
        XCTAssertEqual(rig.server.refusals, [])
        await rig.stop()
    }

    // MARK: A ping that stays without an answer

    /// The socket lives, as its output shows, and one ping was never answered. Another one is.
    func testOutputBehindAnUnansweredPingIsAskedAgain() async {
        let rig = await dead()
        rig.pane.stream.send(text: "a")
        let s = socket(rig)
        s.ignoresPings = true
        await rig.until(20) { !rig.pane.stream.isCurrent }
        s.flow.down.isStuck = false
        for i in 0..<60 { rig.clock.after(Double(i) * 5) { rig.server.write(10, in: "block:1") } }
        await rig.clock.advance(by: 70)
        XCTAssertFalse(s.isOver, "its bytes come")
        s.ignoresPings = false
        await rig.until(12) { rig.pane.stream.isCurrent }
        XCTAssertTrue(rig.pane.stream.isCurrent)
        XCTAssertEqual(rig.sockets(of: rig.pane).count, 1)
        await rig.stop()
    }

    // MARK: Paused, and away

    /// Reading pauses while a key is out, and goes on once it was answered.
    func testAKeyAnsweredWhileNobodyReadsIsWatchedOnceSomebodyDoes() async {
        let rig = await dead()
        rig.pane.stream.send(text: "x")
        rig.pane.stream.pauseReading()
        await rig.clock.advance(by: 1)
        XCTAssertEqual(typed(rig), ["x"])
        rig.pane.stream.resumeReading()
        await rig.until(10) { !rig.pane.stream.isCurrent }
        XCTAssertFalse(rig.pane.stream.isCurrent)
        await rig.stop()
    }

    /// A key is answered behind the fence while nobody reads: its question waits for the reader.
    func testAnAnswerWhileNobodyReadsSendsNoPing() async {
        let rig = await dead()
        rig.pane.stream.send(text: "a")
        await rig.clock.advance(by: 6)
        let control = rig.transport.controls[0].flow
        control.up.isStuck = true
        rig.pane.stream.send(text: "b")
        await rig.until(5) { !rig.pane.stream.isCurrent }
        rig.pane.stream.pauseReading()
        await rig.clock.advance(by: 0.5)
        let pings = socket(rig).pings.count
        control.up.isStuck = false
        await rig.clock.advance(by: 5)
        XCTAssertEqual(typed(rig), ["a", "b"])
        XCTAssertEqual(socket(rig).pings.count, pings)
        socket(rig).flow.down.isStuck = false
        rig.pane.stream.resumeReading()
        await rig.clock.advance(by: 2)
        XCTAssertEqual(socket(rig).pings.count, pings + 1)
        XCTAssertTrue(rig.pane.stream.isCurrent)
        await rig.stop()
    }

    /// A ping that was decided on leaves a moment later. By then the app may be away, or nobody reads.
    func testAPingLooksAgainAsItLeaves() async {
        let ways: [(String, @MainActor (TerminalStream) -> Void)] = [
            ("background", { $0.control.enteredBackground() }), ("paused", { $0.pauseReading() }),
        ]
        for (name, happens) in ways {
            let link = FakeLink()
            let (s, _, log) = await current(link)
            let pings = link.sockets[0].pings
            s.wake()
            happens(s)
            await settle()
            XCTAssertEqual(link.sockets[0].pings, pings, name)
            s.resumeReading()
            s.wake()
            await settle()
            XCTAssertGreaterThan(link.sockets[0].pings, pings, "\(name): asked once it may be")
            end(s, log)
        }
    }

    // MARK: What a stop throws away

    /// A key waits behind the fence as the pane goes. It is lost, and that is said, as `park()` says it.
    func testAKeyThatAStopThrowsAwayIsSaid() async {
        for (held, says) in [(true, true), (false, false)] {
            let link = FakeLink()
            let (s, _, log) = await current(link)
            var notices: [TerminalStream.Notice] = []
            s.onFenceNotice = { notices.append($0) }
            s.wake()
            await settle()
            if held { s.send(text: "x") }
            s.stop()
            XCTAssertEqual(notices, says ? [.stillReconnecting] : [])
            XCTAssertEqual(link.written, [])
            end(s, log)
        }
    }
}
