import XCTest
@testable import RexKit

/// The data socket a launch opens ahead of its first pane: when the connection dials it, and everything that closes
/// it. No real time passes.
@MainActor
final class SpareSocketTests: XCTestCase {
    private var clock: FakeControlClock!
    private var sockets: FakeControlSockets!
    private var control: RexControl!
    private let started = ContinuousClock.now

    override func setUp() async throws {
        clock = FakeControlClock()
        clock.yields = 40
        sockets = FakeControlSockets()
        sockets.supportsSpareDataSocket = true
        control = make(sockets)
    }

    override func tearDown() async throws {
        control.disconnect()
        await pump()
        control = nil
    }

    private func make(_ sockets: FakeControlSockets, opensTab: Bool = true) -> RexControl {
        var policy = ReconnectPolicy()
        policy.fullJitterFirst = false
        policy.jitter = 0
        let c = RexControl(address: "https://desk.example.ts.net", client: ClientInfo(name: "test", version: "0", label: "test"),
                           clock: clock, transport: sockets, governor: ReconnectGovernor(policy: policy), random: { 0.5 })
        c.opensTab = opensTab
        c.spare.now = { [unowned self] in now }
        return c
    }

    /// The fake clock's time as a socket says it.
    private var now: ContinuousClock.Instant { started + .seconds(clock.uptime) }
    private var spare: FakeSocket { sockets.data[sockets.data.count - 1].socket }
    private func isGone(_ s: FakeSocket) -> Bool { s.closed || s.aborted }

    /// An attempt whose hello the socket has taken, with its spare dialled.
    private func dialled() async {
        control.startConnecting()
        sockets.last.takeLastSend()
        await pump()
        XCTAssertEqual(sockets.data.count, 1)
    }

    // MARK: When

    func testItIsDialledOnceTheHelloIsTakenAndNotBefore() async {
        control.startConnecting()
        await pump()
        XCTAssertEqual(sockets.data.count, 0, "a computer that hasn't answered gets no second socket")
        sockets.last.takeLastSend()
        await pump()
        XCTAssertEqual(sockets.data.map(\.subprotocol), ["rex.data.terminal.v1"])
        XCTAssertEqual(spare.sent.count, 0)
        sockets.last.takeLastSend()
        await pump()
        XCTAssertEqual(sockets.data.count, 1, "said twice, dialled once")
        XCTAssertFalse(isGone(spare))
    }

    /// The computer takes the connection and never answers the upgrade.
    func testAComputerThatNeverAnswersGetsNone() async {
        control.startConnecting()
        await clock.advance(by: 120)
        XCTAssertGreaterThan(sockets.count, 1)
        XCTAssertEqual(sockets.data.count, 0)
    }

    func testNoneWithoutATabOverSSHOrForOneShortJob() async {
        for refused in ["no tab", "one connection for all", "once"] {
            let own = FakeControlSockets()
            own.supportsSpareDataSocket = refused != "one connection for all"
            let c = make(own, opensTab: refused != "no tab")
            c.triesOnce = refused == "once"
            c.startConnecting()
            own.last.takeLastSend()
            await pump()
            XCTAssertEqual(own.data.count, 0, refused)
            c.disconnect()
        }
    }

    /// URLSession may hand over the welcome before it says that the hello was taken.
    func testAWelcomeThatIsFasterThanTheWordOfTheHelloLeavesNoSpare() async {
        control.startConnecting()
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
        sockets.last.takeLastSend()
        await pump()
        XCTAssertEqual(sockets.data.count, 0)
    }

    /// The route changed, so the attempt has a new socket.
    func testTheWordOfAnOlderSocketsHelloDialsNothing() async {
        control.startConnecting()
        let old = sockets.last
        control.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
        await pump()
        XCTAssertEqual(sockets.count, 2)
        XCTAssertEqual(control.state, .connecting)
        old.takeLastSend()
        await pump()
        XCTAssertEqual(sockets.data.count, 0)
        sockets.last.takeLastSend()
        await pump()
        XCTAssertEqual(sockets.data.count, 1, "the attempt's new socket has its own")
    }

    func testTheWordOfTheHelloInTheBackgroundDialsNothing() async {
        control.startConnecting()
        let socket = sockets.last
        control.enteredBackground()
        socket.takeLastSend()
        await pump()
        XCTAssertEqual(sockets.data.count, 0)
    }

    /// Later connections have panes that resume.
    func testOnlyUntilTheFirstWelcome() async {
        await dialled()
        sockets.last.welcome()
        await pump()
        sockets.last.failReceive()
        await clock.advance(by: 30)
        XCTAssertGreaterThan(sockets.count, 1)
        sockets.last.takeLastSend()
        await pump()
        XCTAssertEqual(sockets.data.count, 1)
    }

    /// By the time a later attempt gets through, the launch has opened something else.
    func testAFirstAttemptThatFailsEndsTheWish() async {
        control.startConnecting()
        sockets.last.failReceive()
        for _ in 0..<60 where sockets.count == 1 { await clock.advance(by: 0.5) }
        XCTAssertEqual(control.state, .connecting)
        sockets.last.takeLastSend()
        await pump()
        XCTAssertEqual(sockets.data.count, 0)
        XCTAssertFalse(control.opensTab)
    }

    /// The launch went elsewhere.
    func testTheWishTakenBackClosesTheOneHeldAndDialsNone() async {
        for welcomed in [false, true] {
            let own = FakeControlSockets()
            own.supportsSpareDataSocket = true
            let c = make(own)
            c.startConnecting()
            own.last.takeLastSend()
            await pump()
            if welcomed { own.last.welcome(); await pump() }
            c.opensTab = false
            XCTAssertTrue(isGone(own.data[0].socket), "in the same turn")
            XCTAssertNil(c.takeSpareSocket())
            c.disconnect()
        }
        control.startConnecting()
        control.opensTab = false
        sockets.last.takeLastSend()
        await pump()
        XCTAssertEqual(sockets.data.count, 0)
    }

    func testOnlyOverHTTPS() throws {
        for (address, supports) in [("https://desk.example.ts.net", true), ("http://desk.example.ts.net", false)] {
            let transport = try XCTUnwrap(URLSessionTransport(address: address))
            XCTAssertEqual(transport.supportsSpareDataSocket, supports, address)
            transport.finish(closing: nil)
        }
    }

    // MARK: Taken

    func testItIsTakenOnceAndOnlyWhenConnected() async {
        await dialled()
        XCTAssertNil(control.takeSpareSocket())
        sockets.last.welcome()
        await pump()
        let taken = control.takeSpareSocket()
        XCTAssertTrue(taken?.socket === spare)
        XCTAssertNil(control.takeSpareSocket())
        XCTAssertFalse(isGone(spare))
    }

    /// The server closes a stream that gets a normal close: nothing of the spare's may still run once it is a stream's.
    func testNothingClosesATakenOneLater() async {
        await dialled()
        spare.opened = now
        sockets.last.welcome()
        await pump()
        await clock.advance(by: 3.9)
        let taken = control.takeSpareSocket()
        XCTAssertNotNil(taken)
        taken?.clock.start(within: ProgressWait(seconds: 1000)) { [clock] in await clock!.sleep(seconds: $0 / .seconds(1)) }
        // Past its own 4 s and past the deadline of its dial.
        await clock.advance(by: control.policy.connectDeadline(expensive: false))
        XCTAssertEqual(control.state, .connected)
        XCTAssertFalse(isGone(spare))
        XCTAssertEqual(taken?.ended, false)
    }

    // MARK: Its end

    func testEveryEndOfTheAttemptClosesIt() async {
        for end in ["drop", "disconnect", "background", "route", "deadline"] {
            let own = FakeControlSockets()
            own.supportsSpareDataSocket = true
            let c = make(own)
            c.startConnecting()
            own.last.takeLastSend()
            await pump()
            let spare = own.data[0].socket
            XCTAssertFalse(isGone(spare), end)
            switch end {
            case "drop": own.last.failReceive()
            case "disconnect": c.disconnect()
            case "background": c.enteredBackground()
            case "route": c.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
            default: await clock.advance(by: c.policy.connectDeadline(expensive: false) + 0.1)
            }
            await pump()
            XCTAssertTrue(isGone(spare), end)
            c.disconnect()
        }
    }

    func testAfterTheWelcomeADropTheBackgroundAndANewRouteCloseIt() async {
        for end in ["drop", "background", "route"] {
            let own = FakeControlSockets()
            own.supportsSpareDataSocket = true
            let c = make(own)
            c.startConnecting()
            own.last.takeLastSend()
            await pump()
            own.last.welcome()
            await pump()
            XCTAssertEqual(c.state, .connected)
            let spare = own.data[0].socket
            XCTAssertFalse(isGone(spare), end)
            switch end {
            case "drop": own.last.failReceive()
            case "background": c.enteredBackground()
            default: c.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
            }
            await pump()
            XCTAssertTrue(isGone(spare), end)
            XCTAssertNil(c.takeSpareSocket(), end)
            c.disconnect()
        }
    }

    /// The server counts from the upgrade, so a dial that took 3 s leaves the whole 4 s.
    func testNobodyTakesItItIsClosedFourSecondsAfterItOpened() async {
        await dialled()
        sockets.last.welcome()
        await clock.advance(by: 3)
        spare.opened = now
        await clock.advance(by: 3.9)
        XCTAssertFalse(isGone(spare))
        await clock.advance(by: 0.2)
        XCTAssertTrue(spare.closed)
        XCTAssertNil(control.takeSpareSocket())
    }

    /// One that never opens has the deadline of any dial.
    func testADialThatNeverEndsIsClosedAtItsDeadline() async {
        await dialled()
        sockets.last.welcome()
        let deadline = control.policy.connectDeadline(expensive: false)
        await clock.advance(by: deadline - 0.5)
        XCTAssertFalse(isGone(spare))
        await clock.advance(by: 1)
        XCTAssertTrue(spare.closed)
        XCTAssertNil(control.takeSpareSocket())
    }

    /// The dial's deadline is over with the dial: from then on it has its 4 s.
    func testOneThatOpensLateHasItsWholeFourSeconds() async {
        await dialled()
        sockets.last.welcome()
        await clock.advance(by: 9)
        spare.opened = now
        await clock.advance(by: 3.9)
        XCTAssertFalse(isGone(spare))
        await clock.advance(by: 0.2)
        XCTAssertTrue(spare.closed)
    }

    /// A launch dials before the phone's path is reported.
    func testItsDialHasTheLongerDeadlineOfAPathThatIsReportedAsCellular() async {
        await dialled()
        await clock.advance(by: 1)
        control.pathChanged(satisfied: true, expensive: true, interfaceChanged: false)
        sockets.last.welcome()
        let deadline = control.policy.connectDeadline(expensive: true)
        XCTAssertGreaterThan(deadline, control.policy.connectDeadline(expensive: false))
        await clock.advance(by: deadline - 1.5)
        XCTAssertFalse(isGone(spare))
        await clock.advance(by: 1)
        XCTAssertTrue(spare.closed)
    }

    /// Rejected, closed or failed before anybody took it: there is none.
    func testOneThatEndedIsNotGiven() async {
        await dialled()
        sockets.last.welcome()
        await pump()
        spare.drop()
        await pump()
        XCTAssertNil(control.takeSpareSocket())
    }
}

/// What a fresh start does with a spare socket.
@MainActor
final class SpareSocketStreamTests: XCTestCase {
    typealias Sink = StreamSnapshotHandoffTests.Sink

    private var streams: [TerminalStream] = []
    private var time = ContinuousClock.now

    /// A stream that has not started, and a spare socket for it that opened just now.
    private func make(_ link: FakeLink, spare plan: FakeLink.SocketPlan = .welcome()) -> (TerminalStream, Sink, SleepLog, FakeSocket) {
        let sink = Sink()
        let (stream, log) = makeStream(link: link, sink: sink)
        streams.append(stream)
        stream.now = { self.time }
        let socket = FakeSocket(plan)
        socket.opened = time
        let spare = OpenedSocket(socket, at: time, fresh: true, isSpare: true)
        spare.listen()
        link.spare = spare
        return (stream, sink, log, socket)
    }

    private func isLive(_ sink: Sink) async -> Bool { await eventually { sink.statuses.last == .live } }

    func testTheFirstFreshStartTakesItAndDialsNothing() async {
        let link = FakeLink()
        let (stream, sink, log, spare) = make(link)
        stream.start()
        let live = await isLive(sink)
        XCTAssertTrue(live)
        XCTAssertEqual(link.sockets.count, 0)
        XCTAssertEqual(spare.sent.count, 1)
        XCTAssertTrue(spare.isHello)
        XCTAssertEqual(link.count("data.connect"), 1)
        XCTAssertEqual(log.backoffs, [])
        XCTAssertEqual(stream.socketTimes.sockets, 1)
    }

    /// A RESUME goes on a socket of its own, and the spare stays where it is.
    func testAResumeDoesNotTakeIt() async {
        let link = FakeLink()
        let (stream, sink, _, first) = make(link)
        stream.start()
        let live = await isLive(sink)
        XCTAssertTrue(live)
        first.push(Wire.opening)
        let current = await eventually { !stream.isFenced }
        XCTAssertTrue(current)
        let (_, _, _, second) = make(link)
        first.drop()
        let resumed = await eventually { link.sockets.count == 1 && link.sockets[0].isResume }
        XCTAssertTrue(resumed)
        XCTAssertNotNil(link.spare)
        XCTAssertEqual(second.sent.count, 0)
    }

    /// The ticket comes 4 s after the socket opened.
    func testOneTooOldForItsTicketIsReplacedFreely() async {
        let link = FakeLink()
        link.held = ["data.connect"]
        let (stream, sink, log, spare) = make(link)
        stream.start()
        let asked = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(asked)
        XCTAssertEqual(link.sockets.count, 0)
        time += EarlySocket.ageLimit
        link.release()
        let live = await isLive(sink)
        XCTAssertTrue(live)
        XCTAssertEqual(spare.sent.count, 0)
        XCTAssertTrue(spare.closed)
        XCTAssertEqual(link.sockets.count, 1)
        XCTAssertEqual(link.count("data.connect"), 1, "the same ticket")
        XCTAssertEqual(log.backoffs, [])
    }

    /// A dial that takes long isn't age: the server counts from the upgrade.
    func testOneThatStillOpensGetsTheHello() async {
        let link = FakeLink()
        link.held = ["data.connect"]
        let (stream, sink, _, spare) = make(link)
        spare.opened = nil
        stream.start()
        let asked = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(asked)
        time += .seconds(6)
        link.release()
        let live = await isLive(sink)
        XCTAssertTrue(live)
        XCTAssertTrue(spare.isHello)
        XCTAssertEqual(link.sockets.count, 0)
    }

    /// The HELLO waited for a dial that fails, or that its deadline ends: nothing was sent, so the ticket goes on a new
    /// socket at once.
    func testOneThatNeverOpensIsAFreeMiss() async {
        for end in ["failed", "deadline"] {
            let link = FakeLink()
            let (stream, sink, log, spare) = make(link, spare: end == "failed" ? .opening : .stuck)
            spare.opened = nil
            let deadline = DeadlineGate()
            stream.handshakeSleep = deadline.sleep
            stream.start()
            let waits = await eventually { spare.given == 1 && deadline.waiting == 1 }
            XCTAssertTrue(waits, "the HELLO is the spare's: \(end)")
            XCTAssertEqual(link.sockets.count, 0)
            if end == "failed" { spare.drop() } else { deadline.pass() }
            let live = await isLive(sink)
            XCTAssertTrue(live)
            XCTAssertTrue(spare.closed, end)
            XCTAssertEqual(link.sockets.count, 1, end)
            XCTAssertEqual(link.sockets.first?.isHello, true)
            XCTAssertEqual(stream.socketTimes.sockets, 2)
            XCTAssertEqual(link.count("data.connect"), 1, "the same ticket")
            XCTAssertEqual(log.backoffs, [], "no failed start: \(end)")
            XCTAssertFalse(sink.statuses.contains { if case .failed = $0 { return true } else { return false } })
        }
    }

    /// It ends in the turn the ticket comes. Whether the stream hears of that before it hands over the HELLO is open:
    /// nothing leaves on it either way.
    func testOneThatEndsAsItsTicketComesIsAFreeMiss() async {
        let link = FakeLink()
        link.held = ["data.connect"]
        let (stream, sink, log, spare) = make(link, spare: .silent)
        stream.start()
        let asked = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(asked)
        link.release()
        spare.drop()
        let live = await isLive(sink)
        XCTAssertTrue(live)
        XCTAssertEqual(stream.socketTimes.sockets, 2)
        XCTAssertEqual(spare.sent.count, 0)
        XCTAssertEqual(link.sockets.count, 1)
        XCTAssertEqual(link.count("data.connect"), 1, "the same ticket")
        XCTAssertEqual(log.backoffs, [])
    }

    /// The free miss is one: the socket after it fails as any other.
    func testTheSocketAfterAMissFailsAsBefore() async {
        let link = FakeLink()
        link.plans = [.fail]
        let (stream, sink, log, spare) = make(link, spare: .fail)
        stream.start()
        let live = await isLive(sink)
        XCTAssertTrue(live)
        XCTAssertEqual(spare.given, 1)
        XCTAssertEqual(log.backoffs.count, 1)
        XCTAssertEqual(link.sockets.count, 2)
        XCTAssertEqual(link.count("data.connect"), 2)
    }

    /// The connection breaks between the HELLO and its answer, on a socket that doesn't say when anything left.
    func testAHelloThatMayHaveLeftIsNotSentAgain() async {
        let link = FakeLink()
        let (stream, sink, log, spare) = make(link, spare: .silent)
        stream.start()
        let sent = await eventually { spare.isHello }
        XCTAssertTrue(sent)
        XCTAssertNil(spare.firstLeft)
        spare.drop()
        let live = await isLive(sink)
        XCTAssertTrue(live)
        XCTAssertEqual(link.sockets.count, 1)
        XCTAssertEqual(link.count("data.connect"), 2, "a ticket of its own")
        XCTAssertEqual(log.backoffs.count, 1)
    }

    /// The control connection dropped and is back while the spare still opened: its ticket is the old connection's.
    func testATicketOfAnEarlierConnectionIsNotUsedAgain() async {
        let link = FakeLink()
        let (stream, sink, log, spare) = make(link, spare: .opening)
        spare.opened = nil
        stream.start()
        let waits = await eventually { spare.given == 1 }
        XCTAssertTrue(waits)
        link.disconnect()
        link.connect()
        spare.drop()
        let live = await isLive(sink)
        XCTAssertTrue(live)
        XCTAssertEqual(link.count("data.connect"), 2)
        XCTAssertEqual(link.sockets.count, 1)
        XCTAssertEqual(log.backoffs, [], "the start it is owed")
    }

    func testAMissInTheBackgroundDialsNothing() async {
        let link = FakeLink()
        let (stream, _, _, spare) = make(link, spare: .opening)
        spare.opened = nil
        stream.start()
        let waits = await eventually { spare.given == 1 }
        XCTAssertTrue(waits)
        stream.control.enteredBackground()
        await settle()
        XCTAssertTrue(spare.closed)
        XCTAssertEqual(link.sockets.count, 0)
        XCTAssertTrue(stream.waitingForControl)
    }

    /// A REJECT that answers a HELLO used up its ticket: the usual way, with a new one.
    func testARejectedHelloGoesTheUsualWay() async {
        let link = FakeLink()
        let (stream, sink, _, spare) = make(link, spare: .reject(0x02))
        stream.start()
        let live = await isLive(sink)
        XCTAssertTrue(live)
        XCTAssertEqual(spare.sent.count, 1)
        XCTAssertEqual(link.sockets.count, 1)
        XCTAssertEqual(link.count("data.connect"), 2)
    }

    func testItIsTheStreamsFromThereOn() async {
        for step in ["park", "stop", "restart", "background"] {
            let link = FakeLink()
            link.held = ["data.connect"]
            let (stream, _, _, spare) = make(link)
            stream.start()
            let asked = await eventually { link.waitingCount == 1 }
            XCTAssertTrue(asked)
            switch step {
            case "park": stream.park()
            case "stop": stream.stop()
            case "restart": stream.restart()
            default: stream.enteredBackground()
            }
            XCTAssertTrue(spare.closed, step)
            stream.stop()
            link.release()
            await settle()
            XCTAssertEqual(spare.sent.count, 0, step)
        }
    }

    /// The deadline of the HELLO begins as the stream takes the socket, however long that waited.
    func testItsHandshakeHasTheWholeDeadline() async {
        let link = FakeLink()
        let (stream, _, _, spare) = make(link, spare: .silent)
        var waits: [Duration] = []
        stream.handshakeSleep = { waits.append($0); await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in } }
        stream.start()
        let sent = await eventually { spare.isHello && !waits.isEmpty }
        XCTAssertTrue(sent)
        XCTAssertEqual(waits, [.seconds(ReconnectPolicy.standard.connectDeadline)])
    }
}
