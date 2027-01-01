import XCTest
@testable import RexKit

/// When the end of a fresh stream's snapshot is the arrival by itself, and when the socket is asked.
@MainActor
final class StreamSnapshotArrivalTests: XCTestCase {
    typealias Sink = StreamFenceTests.Sink
    private var notices: [TerminalStream.Notice] = []
    private var streams: [TerminalStream] = []
    private var logs: [SleepLog] = []

    override func tearDown() async throws {
        for s in streams { s.stop() }
        for log in logs { for d in log.held { log.release(d) } }
        (streams, logs) = ([], [])
    }

    /// A pane that is on screen and starts afresh, with "x" typed at the screen it shows. Its HELLO is out on a
    /// link whose round trip is 200 ms, and its pongs come when the test says so.
    private func starting(trip: Double? = 0.2, revision: Int = RexAPI.snapshotAtHello,
                          plans: [FakeLink.SocketPlan] = [.silent]) async -> (TerminalStream, FakeSocket, SleepLog, FakeLink) {
        let link = FakeLink(), sink = Sink()
        sink.screenItHeld = true
        let (s, log) = makeStream(link: link, sink: sink)
        log.held = [typedLife]
        logs.append(log)
        streams.append(s)
        s.onActionFailed = { [weak self] in self?.notices.append($0) }
        s.start()
        await catchUp(s, link)
        link.onOpen = { $0.pingPlan = .held }
        link.plans = plans
        s.control.serverRevision = revision
        // Where the phone is, as the app is told at its start.
        s.control.pathChanged(satisfied: true, expensive: false, interfaceChanged: false)
        if let trip { s.control.measureForTesting(trip) }
        s.restart()
        let out = await eventually { link.sockets.count == 1 + plans.count && link.sockets.last?.sent.count == 1 }
        XCTAssertTrue(out)
        s.send(text: "x")
        return (s, link.sockets.last!, log, link)
    }

    private func pass(_ time: Duration, _ s: TerminalStream) {
        let now = s.now() + time
        s.now = { now }
    }

    private func settled(_ s: TerminalStream) async -> Bool { await eventually { !s.isFenced && !s.hasPendingInput } }

    func testAnEndInTimeIsTheArrival() async {
        let (s, socket, _, link) = await starting()
        pass(.milliseconds(350), s)
        socket.push(FakeLink.welcome())
        socket.push(Wire.opening)
        let down = await settled(s)
        XCTAssertTrue(down)
        XCTAssertEqual(socket.pings, 0)
        await settle()
        XCTAssertEqual(link.written, ["x"])
        XCTAssertEqual(notices, [])
    }

    /// The pong decides: nothing goes before it, and all of it once after it.
    private func asks(_ s: TerminalStream, _ socket: FakeSocket, _ link: FakeLink, _ why: String) async {
        let asked = await eventually { socket.waitingPings == 1 }
        XCTAssertTrue(asked, why)
        await settle()
        XCTAssertTrue(s.isFenced, why)
        XCTAssertEqual(link.written, [], why)
        socket.pong()
        let down = await settled(s)
        XCTAssertTrue(down, why)
        await settle()
        XCTAssertEqual(link.written, ["x"], why)
    }

    /// Both sat in one stall: nothing between the two says how old the screen is.
    func testAWelcomeAndAnEndThatComeTogetherLateAreAskedAfter() async {
        let (s, socket, _, link) = await starting()
        pass(.seconds(5), s)
        socket.push(FakeLink.welcome())
        socket.push(Wire.opening)
        await asks(s, socket, link, "5 s old")
    }

    func testASnapshotThatTakesLongerIsAskedAfter() async {
        let (s, socket, _, link) = await starting()
        pass(.milliseconds(200), s)
        socket.push(FakeLink.welcome())
        await settle()
        pass(.milliseconds(151), s)
        socket.push(Wire.opening)
        await asks(s, socket, link, "351 ms after the HELLO")
    }

    /// The socket opened long after the HELLO was given to it, and says so.
    func testTheTimeRunsFromWhenTheOpenSocketTookTheHello() async {
        let (s, socket, _, link) = await starting()
        pass(.milliseconds(600), s)
        socket.firstLeft = s.now()
        pass(.milliseconds(210), s)
        socket.push(FakeLink.welcome())
        socket.push(Wire.opening)
        let down = await settled(s)
        XCTAssertTrue(down)
        XCTAssertEqual(socket.pings, 0)
        await settle()
        XCTAssertEqual(link.written, ["x"])
    }

    func testWithoutAMeasuredTripTheSocketIsAsked() async {
        let (s, socket, _, link) = await starting(trip: nil)
        socket.push(FakeLink.welcome())
        socket.push(Wire.opening)
        await asks(s, socket, link, "no round trip was measured")
    }

    func testAServerWhoseSnapshotsMomentIsNotKnownIsAsked() async {
        let (s, socket, _, link) = await starting(revision: RexAPI.snapshotAtHello - 1)
        socket.push(FakeLink.welcome())
        socket.push(Wire.opening)
        await asks(s, socket, link, "an older server")
    }

    func testASecondHelloOfOneStartIsAskedAfter() async {
        let (s, socket, _, link) = await starting(plans: [.reject(0x02), .silent])
        socket.push(FakeLink.welcome())
        socket.push(Wire.opening)
        await asks(s, socket, link, "the second HELLO")
    }

    func testTheRestOfASnapshotAfterAResumeIsAskedAfter() async {
        let (s, first, _, link) = await starting()
        first.push(FakeLink.welcome())
        first.push(Snapshots.envelope)
        await settle()
        link.plans = [.silent]
        first.drop()
        let out = await eventually { link.sockets.count == 3 && link.sockets[2].isResume }
        XCTAssertTrue(out)
        let socket = link.sockets[2]
        socket.push(FakeLink.welcome())
        socket.push(Array(Wire.opening.dropFirst(Snapshots.envelope.count)))
        await asks(s, socket, link, "a RESUME")
    }

    /// The resize may have come after the snapshot was taken, and what it does to the screen is still on its way.
    func testAClaimThatIsOutOrWasAnsweredMeanwhileIsAskedAfter() async {
        for answeredFirst in [true, false] {
            let (s, socket, _, link) = await starting()
            s.setClaimPending(true)
            if answeredFirst { s.setClaimPending(false) }
            socket.push(FakeLink.welcome())
            socket.push(Wire.opening)
            let asked = await eventually { socket.waitingPings == 1 }
            XCTAssertTrue(asked)
            socket.pong()
            await settle()
            if !answeredFirst {
                XCTAssertTrue(s.isFenced, "the claim is still out")
                s.setClaimPending(false)
            }
            let down = await settled(s)
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.written, ["x"])
        }
    }

    /// A pane that comes on screen claims its size while its socket still opens: the server had the new size before the
    /// HELLO reached it, so the snapshot has it too.
    func testAClaimAnsweredBeforeTheHelloLeftDoesNotCount() async {
        let (s, socket, _, link) = await starting()
        s.setClaimPending(true)
        pass(.milliseconds(300), s)
        s.setClaimPending(false)
        pass(.milliseconds(300), s)
        socket.firstLeft = s.now()
        pass(.milliseconds(210), s)
        socket.push(FakeLink.welcome())
        socket.push(Wire.opening)
        let down = await settled(s)
        XCTAssertTrue(down)
        XCTAssertEqual(socket.pings, 0)
        await settle()
        XCTAssertEqual(link.written, ["x"])
    }

    /// The snapshot has the claim's new size, and the program may still have to redraw for it: the keys that wait keep
    /// the redraw's 700 ms, whether it comes 200 ms behind the end or not at all.
    func testARedrawForAClaimAnsweredBeforeTheHelloIsWaitedFor() async {
        for redraws in [true, false] {
            notices = []
            let (s, socket, log, link) = await starting()
            let sink = log.sink as? Sink, timing = s.fence.timing
            log.held.formUnion([timing.redrawStart, timing.redrawCap])
            s.setClaimPending(true)
            pass(.milliseconds(300), s)
            s.resizedBehindFence(cols: 60, rows: 24)
            s.setClaimPending(false)
            pass(.milliseconds(300), s)
            socket.firstLeft = s.now()
            pass(.milliseconds(210), s)
            socket.push(FakeLink.welcome())
            socket.push(Wire.snapshot + Wire.resize(cols: 60, rows: 24, owner: "client:test"))
            await settle()
            pass(.milliseconds(200), s)
            await settle()
            XCTAssertEqual(socket.pings, 0, "the end was the arrival")
            XCTAssertTrue(s.isFenced)
            XCTAssertTrue(s.awaitsRedraw)
            XCTAssertEqual(link.written, [], "over the old drawing")
            if redraws {
                sink?.screenItHeld = false
                socket.push(Array("drawn for 60 columns".utf8))
            } else {
                log.release(timing.redrawStart)
            }
            let down = await settled(s)
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.written, redraws ? [] : ["x"])
            XCTAssertEqual(notices, redraws ? [.paneChanged] : [])
        }
    }

    /// The redraw's 700 ms, from the resize's answer, are over 5 ms after an end that came in time. What the program
    /// writes right behind that end still starts the quiet over, and the key is held to the screen that leaves.
    func testTheEndOfTheRedrawsTimeLeavesTheQuietAfterTheArrival() async {
        for writes in [true, false] {
            notices = []
            let (s, socket, log, link) = await starting()
            let sink = log.sink as? Sink, timing = s.fence.timing, quiets = [timing.quiet, timing.resizeQuiet]
            log.held.formUnion([timing.redrawStart, timing.redrawCap] + quiets)
            s.setClaimPending(true)
            s.resizedBehindFence(cols: 60, rows: 24)
            s.setClaimPending(false)
            pass(.milliseconds(490), s)
            socket.firstLeft = s.now()
            pass(.milliseconds(205), s)
            socket.push(FakeLink.welcome())
            socket.push(Wire.snapshot + Wire.resize(cols: 60, rows: 24, owner: "client:mac"))
            await settle()
            XCTAssertEqual(socket.pings, 0, "the end was the arrival")
            log.release(timing.redrawStart)
            await settle()
            XCTAssertTrue(s.isFenced, "5 ms of quiet")
            XCTAssertEqual(link.written, [])
            if writes {
                sink?.screenItHeld = false
                socket.push(Array("Delete all? [y/N]".utf8))
                await settle()
                XCTAssertTrue(s.isFenced, "the quiet began again")
            }
            for quiet in quiets { log.release(quiet) }
            let down = await settled(s)
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.written, writes ? [] : ["x"])
            XCTAssertEqual(notices, writes ? [.paneChanged] : [])
        }
    }

    /// The HELLO left over Wi-Fi, and the phone is on 3G now: that route's longer trip doesn't excuse an end that
    /// was stuck on the old one. A report whose change hasn't settled yet counts as much.
    func testAChangeOfRouteSinceTheHelloIsAskedAfter() async {
        for settledChange in [true, false] {
            let (s, socket, log, link) = await starting(trip: 0.02)
            s.control.pathChanged(satisfied: true, expensive: settledChange, interfaceChanged: false)
            log.held.insert(.seconds(s.control.dataHandshakeWait.seconds()) * 2)
            if settledChange { s.control.measureForTesting(0.3) }
            pass(settledChange ? .milliseconds(400) : .milliseconds(100), s)
            socket.push(FakeLink.welcome())
            socket.push(Wire.opening)
            await asks(s, socket, link, "settled: \(settledChange)")
        }
    }

    /// What was measured before such a report may be another route's, for a HELLO that leaves after it too.
    func testATripFromBeforeAReportOfThePathCountsNoMore() async {
        let (s, _, _, link) = await starting(trip: 0.4)
        s.control.pathChanged(satisfied: true, expensive: false, interfaceChanged: false)
        link.plans = [.silent]
        s.restart()
        let out = await eventually { link.sockets.count == 3 && link.sockets[2].sent.count == 1 }
        XCTAssertTrue(out)
        pass(.milliseconds(500), s)
        link.sockets[2].push(FakeLink.welcome())
        link.sockets[2].push(Wire.opening)
        await asks(s, link.sockets[2], link, "500 ms on a route nobody measured")
    }

    /// What the program wrote behind the snapshot comes in the same message or right after it.
    func testOutputRightBehindTheEndStartsTheQuietOver() async {
        let (s, socket, log, link) = await starting()
        let quiet = s.fence.timing.quiet
        log.held.formUnion([quiet, s.fence.timing.cap])
        socket.push(FakeLink.welcome())
        socket.push(Wire.opening + Array("one".utf8))
        let before = log.asked.filter { $0 == quiet }.count
        let waits = await eventually { log.asked.filter { $0 == quiet }.count == before + 1 }
        XCTAssertTrue(waits)
        socket.push(Array("two".utf8))
        await settle()
        log.release(quiet)
        await settle()
        XCTAssertTrue(s.isFenced)
        XCTAssertEqual(link.written, [])
        log.release(quiet)
        let down = await settled(s)
        XCTAssertTrue(down)
        XCTAssertEqual(socket.pings, 0)
    }

    /// No pong of this socket was read, and a later one is still judged by this link's trip.
    func testALaterPongIsJudgedByTheLinksTrip() async {
        let (s, socket, log, _) = await starting(trip: 0.4)
        log.held.formUnion([s.wakeTimeout, s.wakeGrace])
        socket.push(FakeLink.welcome())
        socket.push(Wire.opening)
        let down = await settled(s)
        XCTAssertTrue(down)
        s.wake()
        let asked = await eventually { socket.waitingPings == 1 }
        XCTAssertTrue(asked)
        socket.push(Array("written meanwhile".utf8))
        await settle()
        pass(.milliseconds(450), s)
        socket.pong()
        let current = await settled(s)
        XCTAssertTrue(current)
        XCTAssertEqual(socket.pings, 1, "450 ms is no old pong on a link of 400 ms")
    }
}
