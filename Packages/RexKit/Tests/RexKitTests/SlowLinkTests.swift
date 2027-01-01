import XCTest
@testable import RexKit

/// What makes a link slow (`RexControl.linkIsSlow`), what clears it, and how many calls it takes at once. No real time passes.
@MainActor
final class SlowLinkTests: XCTestCase {
    private var clock: FakeControlClock!
    private var sockets: FakeControlSockets!
    private var control: RexControl!

    override func setUp() async throws {
        clock = FakeControlClock()
        clock.yields = 40
        sockets = FakeControlSockets()
        control = RexControl(address: "https://desk.example.ts.net", client: ClientInfo(name: "test", version: "0", label: "test"),
                             clock: clock, transport: sockets, random: { 0.5 })
    }

    override func tearDown() async throws {
        control.disconnect()
        await pump()
        control = nil
    }

    /// Connects over a link whose socket takes `setup` to open and whose server answers the hello after `answer`.
    private func connect(setup: Double = 0, answer: Double) async {
        let control = control!
        Task { @MainActor in try? await control.connect() }
        await pump()
        await clock.advance(by: setup)
        sockets.last.takeLastSend()
        await clock.advance(by: answer)
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
    }

    private func answer(_ request: String) {
        sockets.last.deliver(#"{"type":"response","id":"\#(JSONCodec.decode(request)?.str("id") ?? "")","payload":{}}"#)
    }

    private func call(_ method: String = "session.list", answeredAfter seconds: Double) async throws {
        let control = control!
        let call = Task { @MainActor in _ = try await control.call(method) }
        await pump()
        await clock.advance(by: seconds)
        answer(try XCTUnwrap(sockets.last.sent.last))
        try await call.value
    }

    /// Sends `count` calls in this turn, through `gate` if there is one, and returns the requests.
    private func send(_ count: Int = 1, _ method: String = "server.version", through gate: CallGate? = nil) async -> [String] {
        let control = control!, seen = sockets.last.sent.count
        for _ in 0..<count {
            Task { @MainActor in
                guard let gate else { return _ = try? await control.call(method) }
                await gate.run { _ = try? await control.call(method) }
            }
        }
        await pump()
        return Array(sockets.last.sent[seen...])
    }

    /// The gate of a sync's reads, as wide as the connection says.
    private func gate() -> CallGate {
        let gate = CallGate(limit: control.callWidth, isMeasured: true)
        control.onCallWidth = { gate.limit = $0 }
        return gate
    }

    /// The server's answers to `requests`, which arrive now.
    private func answer(_ requests: some Sequence<String>, with body: String = #""payload":{}"#) async {
        for r in requests {
            sockets.last.deliver(#"{"type":"response","id":"\#(JSONCodec.decode(r)?.str("id") ?? "")",\#(body)}"#)
            await pump(40)
        }
    }

    private func pong(after seconds: Double) async {
        await clock.advance(by: seconds)
        sockets.last.answerPing()
        await pump()
    }

    private func path(cellular: Bool, settled: Bool = false) {
        control.pathChanged(satisfied: true, expensive: cellular, interfaceChanged: settled)
    }

    /// Before a link is measured its path says what it is, and then the measure alone, from the first answer on.
    func testTheHellosAnswerSaysWhetherALinkIsSlowOnEveryPath() async {
        for cellular in [false, true] {
            for (trip, slow) in [(0.03, false), (0.149, false), (0.151, true), (0.4, true)] {
                control.disconnect()
                path(cellular: !cellular)
                path(cellular: cellular)
                XCTAssertEqual(control.linkIsSlow, cellular, "not measured")
                var atTheWelcome: Bool?
                control.observeConnected { [unowned self] in atTheWelcome = self.control.linkIsSlow; return false }
                await connect(answer: trip)
                XCTAssertEqual(atTheWelcome, slow, "known to whoever waited for the welcome: \(trip) s, cellular \(cellular)")
                XCTAssertEqual(control.onExpensivePath, cellular, "money still goes by the path")
            }
        }
    }

    func testTheSocketsSetupDoesNotCount() async {
        await connect(setup: 3, answer: 0.02)
        XCTAssertFalse(control.linkIsSlow)
    }

    func testOneFastAnswerClearsItAndOneSlowOneSetsNothing() async throws {
        await connect(answer: 0.4)
        try await call(answeredAfter: 0.3)
        try await call(answeredAfter: 0.12)
        XCTAssertTrue(control.linkIsSlow, "between the two limits it stays as it is")
        try await call(answeredAfter: 0.02)
        XCTAssertFalse(control.linkIsSlow, "the first packet was late, the link is fast")
        try await call(answeredAfter: 0.5)
        try await call("client.perform", answeredAfter: 3)
        try await call("client.perform", answeredAfter: 3)
        try await call("client.perform", answeredAfter: 3)
        XCTAssertFalse(control.linkIsSlow, "a call may take the server long")
        for _ in 0..<3 { try await call(answeredAfter: 2) }
        XCTAssertTrue(control.linkIsSlow, "nothing came back fast for a while")
    }

    /// The deadlines go by the path alone: the measure neither lengthens the time until a pane checks its own socket nor
    /// shortens a cellular one's.
    func testTheDeadlinesDoNotFollowTheMeasure() async {
        for (cellular, trip, deadline) in [(false, 0.4, 10.0), (true, 0.02, 20.0)] {
            control.disconnect()
            path(cellular: cellular)
            await connect(answer: trip)
            XCTAssertNotEqual(control.linkIsSlow, cellular)
            control.checkLiveness()
            await clock.advance(by: deadline - 0.1)
            XCTAssertEqual(control.state, .connected, "cellular \(cellular)")
            await clock.advance(by: 0.2)
            XCTAssertNotEqual(control.state, .connected, "cellular \(cellular)")
        }
    }

    /// The ping that asks whether the connection survived a change of route measures the new one. Until then the old
    /// verdict stays, except between cellular and Wi-Fi.
    func testAnotherRouteIsMeasuredByItsPing() async {
        await connect(answer: 0.4)
        path(cellular: false, settled: true)
        XCTAssertTrue(control.linkIsSlow, "nothing says the new route is faster yet")
        await clock.advance(by: 0.02)
        sockets.last.answerPing()
        await pump()
        XCTAssertFalse(control.linkIsSlow)
        path(cellular: true)
        XCTAssertTrue(control.linkIsSlow, "cellular, and not measured")
        await pong(after: 0.03)
        XCTAssertFalse(control.linkIsSlow, "5G")
        path(cellular: true, settled: true)
        XCTAssertTrue(control.linkIsSlow, "another cellular route: nothing says it is as fast")
        await pong(after: 0.03)
        XCTAssertFalse(control.linkIsSlow)
        path(cellular: true, settled: true)
        await pong(after: 0.3)
        XCTAssertTrue(control.linkIsSlow)
    }

    /// Where the phone is, told at last: no other route. What was measured stays, and so does what is being measured.
    func testThePathsFirstReportLeavesTheMeasureAlone() async throws {
        for (trip, slow) in [(0.03, false), (0.3, true)] {
            for welcomeFirst in [true, false] {
                let why = "\(trip) s, the welcome first: \(welcomeFirst)"
                control.disconnect()
                control = RexControl(address: "https://desk.example.ts.net", client: ClientInfo(name: "test", version: "0", label: "test"),
                                     clock: clock, transport: sockets, random: { 0.5 })
                let control = control!
                Task { @MainActor in try? await control.connect() }
                await pump()
                sockets.last.takeLastSend()
                if !welcomeFirst { path(cellular: true) }
                await clock.advance(by: trip)
                sockets.last.welcome()
                await pump()
                let out = await send()
                if welcomeFirst { path(cellular: true) }
                XCTAssertEqual(control.linkIsSlow, slow, why)
                XCTAssertTrue(control.onExpensivePath, why)
                XCTAssertEqual(sockets.last.pings, 0, why)
                if slow {
                    await clock.advance(by: 0.03)
                    await answer(out)
                    XCTAssertFalse(control.linkIsSlow, "a call that was out as the report came counts")
                }
            }
        }
    }

    /// With no path the phone is nowhere else: the verdict, the deadlines and what costs money stay as they were.
    func testALostPathIsNoOtherKindOfPath() async {
        path(cellular: true)
        await connect(answer: 0.03)
        control.pathChanged(satisfied: false, expensive: false, interfaceChanged: false)
        XCTAssertFalse(control.linkIsSlow)
        XCTAssertTrue(control.onExpensivePath)
        path(cellular: true)
        XCTAssertFalse(control.linkIsSlow, "a blip")
        XCTAssertEqual(sockets.last.pings, 0)
    }

    /// Between cellular and Wi-Fi one ping measures at once, before the route has settled. It only measures: with no
    /// pong the connection ends when the keepalive finds it, as if that ping had never gone.
    func testAnotherKindOfPathIsMeasuredAtOnceByAPingThatEndsNothing() async {
        let policy = ReconnectPolicy.standard
        for cellular in [true, false] {
            for answered in [true, false] {
                control.disconnect()
                path(cellular: !cellular)
                await connect(answer: 0.03)
                path(cellular: cellular)
                XCTAssertEqual(sockets.last.pings, 1)
                XCTAssertEqual(control.linkIsSlow, cellular, "not measured")
                if answered {
                    await pong(after: cellular ? 0.03 : 0.3)
                    XCTAssertEqual(control.linkIsSlow, !cellular)
                    XCTAssertEqual(sockets.last.pings, 1, "one is enough")
                } else {
                    let ends = policy.idlePing + policy.pongDeadline(expensive: cellular)
                    await clock.advance(by: ends - 0.5)
                    XCTAssertEqual(control.state, .connected, "cellular \(cellular)")
                    await clock.advance(by: 1)
                    XCTAssertNotEqual(control.state, .connected, "cellular \(cellular)")
                }
            }
        }
    }

    // MARK: The background

    /// A fast answer from before the app left is no word on the cellular link of the return: it may be another place.
    func testAFastCellularLinkIsSlowAfterTheReturnUntilATripSaysOtherwise() async {
        path(cellular: true)
        await connect(answer: 0.03)
        let out = await send()
        await clock.advance(by: 0.01)
        control.enteredBackground()
        control.wake()
        XCTAssertTrue(control.linkIsSlow)
        await clock.advance(by: 0.01)
        await answer(out)
        XCTAssertTrue(control.linkIsSlow, "it was sent before the app left")
        await pong(after: 0.03)
        XCTAssertFalse(control.linkIsSlow)
    }

    /// The app is back while the connection is being made: its welcome is as good as any.
    func testAReturnWhileConnectingLeavesTheWelcomesMeasureAlone() async {
        path(cellular: true)
        let control = control!
        Task { @MainActor in try? await control.connect() }
        await pump()
        sockets.last.takeLastSend()
        await clock.advance(by: 0.01)
        control.wake()
        await clock.advance(by: 0.02)
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(sockets.count, 1)
        XCTAssertFalse(control.linkIsSlow)
    }

    /// The time the phone slept is no round trip, whether the answer is heard before `wake()` or after it. And the ping
    /// of the return, for which the radio wakes, proves no slow link.
    func testTheTimeInTheBackgroundMakesNoFastLinkSlow() async throws {
        for heardFirst in [true, false] {
            control.disconnect()
            path(cellular: false)
            await connect(answer: 0.03)
            for _ in 0..<2 { try await call(answeredAfter: 2) }
            let out = await send()
            control.enteredBackground()
            await clock.advance(by: 60)
            if heardFirst { await answer(out) }
            control.wake()
            if !heardFirst { await answer(out) }
            XCTAssertFalse(control.linkIsSlow, "heard first: \(heardFirst)")
            await pong(after: 2)
            XCTAssertFalse(control.linkIsSlow, "the radio was waking")
            for _ in 0..<2 { try await call(answeredAfter: 2.6) }
            XCTAssertFalse(control.linkIsSlow, "two trips since the return")
        }
    }

    func testASlowLinkStaysSlowOverTheBackgroundAndItsWidthIsShownAnew() async throws {
        for cellular in [true, false] {
            control.disconnect()
            path(cellular: cellular)
            await connect(answer: 0.2)
            _ = await sixtyReads(trip: 0.2, line: 0.002)
            XCTAssertEqual(control.callWidth, 16)
            control.enteredBackground()
            control.wake()
            XCTAssertTrue(control.linkIsSlow)
            XCTAssertEqual(control.callWidth, 4, "cellular \(cellular)")
            await pong(after: 0.12)
            XCTAssertTrue(control.linkIsSlow, "one trip between the limits, cellular \(cellular)")
            for _ in 0..<2 { try await call(answeredAfter: 0.12) }
            XCTAssertFalse(control.linkIsSlow, "the third, cellular \(cellular)")
        }
    }

    /// A ping that was out as the route changed says nothing about the new one: the next one does.
    func testAPingThatWasOutLeavesTheMeasureToTheNext() async {
        for slow in [true, false] {
            await connect(answer: slow ? 0.02 : 0.4)
            control.checkLiveness()
            await clock.advance(by: 0.01)
            let pings = sockets.last.pings
            control.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
            await pong(after: 0.02)
            XCTAssertEqual(control.linkIsSlow, !slow, "not measured yet")
            XCTAssertEqual(sockets.last.pings, pings + 1)
            await clock.advance(by: slow ? 0.3 : 0.02)
            sockets.last.answerPing()
            await pump()
            XCTAssertEqual(control.linkIsSlow, slow)
            XCTAssertEqual(sockets.last.pings, pings + 1, "one measure is enough")
            control.disconnect()
        }
    }

    /// A connection that is lost leaves its route's verdict to the next one, until that one's first answer.
    func testTheVerdictOutlastsTheConnectionUntilTheNextFirstAnswer() async {
        path(cellular: true)
        await connect(answer: 0.02)
        sockets.last.failReceive()
        await pump()
        XCTAssertFalse(control.linkIsSlow)
        for _ in 0..<50 where sockets.count == 1 { await clock.advance(by: 0.1) }
        sockets.last.takeLastSend()
        await clock.advance(by: 0.2)
        XCTAssertFalse(control.linkIsSlow)
        sockets.last.welcome()
        await pump()
        XCTAssertTrue(control.linkIsSlow)
    }

    /// The unseen panes that take turns on a slow link go together once it is known to be fast.
    func testAFastAnswerEndsTheTurnsOfUnseenPanes() async throws {
        path(cellular: true)
        await connect(answer: 0.3)
        let turns = control.snapshotTurns
        var went = 0
        for _ in 0..<3 {
            Task { @MainActor in
                await turns.take(SnapshotTurns.Turn())
                went += 1
            }
        }
        await pump()
        XCTAssertEqual(went, 1)
        try await call(answeredAfter: 0.03)
        XCTAssertEqual(went, 3)
        XCTAssertFalse(turns.isHeld)
    }

    /// What makes one trip long on a fast link: a main thread that was busy for a while, under which a whole sync's
    /// answers wait, and a call or two that take the server long. None is a slow link's spell.
    func testAFastLinkStaysFastThroughWhatMakesSingleTripsLong() {
        var link = LinkSpeed()
        link.answered(sentAt: 0, at: 0.03)
        for i in 0..<48 { link.answered(sentAt: 1, at: 7 + Double(i) / 1000) }
        XCTAssertEqual(link.isSlow, false, "one trip, however many answers")
        link.answered(sentAt: 8, at: 14)
        XCTAssertEqual(link.isSlow, false)
        link.answered(sentAt: 14, at: 14.14)
        link.answered(sentAt: 15, at: 21)
        link.answered(sentAt: 21, at: 27)
        XCTAssertEqual(link.isSlow, false, "one that was not slow came between")
        link.answered(sentAt: 27, at: 27.2, mayBeLong: true)
        XCTAssertEqual(link.isSlow, false, "a large answer, or a program's")
        link.answered(sentAt: 28, at: 28.2)
        XCTAssertEqual(link.isSlow, true)
    }

    /// The shortest trip of this route and socket. One that may be another's time says nothing, unless it is shorter.
    func testTheShortestTripIsThisRoutes() {
        var link = LinkSpeed()
        XCTAssertNil(link.shortestTrip)
        link.answered(sentAt: 0, at: 0.25, mayBeLong: true)
        link.answered(sentAt: 0, at: 0.25, bytes: LinkSpeed.shortAnswer)
        XCTAssertNil(link.shortestTrip)
        link.answered(sentAt: 1, at: 1.5)
        link.answered(sentAt: 2, at: 2.25)
        link.answered(sentAt: 3, at: 4)
        XCTAssertEqual(link.shortestTrip, 0.25)
        link.answered(sentAt: 5, at: 5.125, mayBeLong: true)
        XCTAssertEqual(link.shortestTrip, 0.125)
        link.rerouted(at: 6, costly: false, kindChanged: false)
        XCTAssertNil(link.shortestTrip)
        link.answered(sentAt: 5.5, at: 6.1)
        XCTAssertNil(link.shortestTrip, "it left on the route before")
    }

    /// A call is out as the path is reported anew, with no word yet of another route.
    func testATripFromBeforeASuspectedRouteIsNoShortestOne() async {
        path(cellular: false)
        await connect(answer: 0.02)
        XCTAssertEqual(control.shortestTrip, .seconds(0.02))
        let before = await send()
        await clock.advance(by: 0.25)
        path(cellular: false)
        XCTAssertNil(control.shortestTrip)
        await clock.advance(by: 0.5)
        await answer(before)
        XCTAssertNil(control.shortestTrip, "it left before the report")
        let after = await send()
        await clock.advance(by: 0.25)
        await answer(after)
        XCTAssertEqual(control.shortestTrip, .seconds(0.25))
    }

    func testASlowSpellIsFiveSecondsOfTripsWithNoLongGap() {
        var link = LinkSpeed()
        link.answered(sentAt: 0, at: 0.03)
        for i in 0..<3 { link.answered(sentAt: 1 + Double(i) / 5, at: 1.2 + Double(i) / 5) }
        link.answered(sentAt: 1, at: 6.1)
        XCTAssertEqual(link.isSlow, false, "one that was out with the first of them adds no time to the three")
        for i in 1...10 { link.answered(sentAt: Double(i) * 30, at: Double(i) * 30 + 0.3) }
        XCTAssertEqual(link.isSlow, false, "minutes apart")
        for i in 0..<3 { link.answered(sentAt: 301 + Double(i) * 3, at: 301.3 + Double(i) * 3) }
        XCTAssertEqual(link.isSlow, true)
    }

    /// A link at 120 ms whose first packet was late isn't slow for hours.
    func testThreeTripsInARowUnderTheLimitEndASlowVerdict() {
        var link = LinkSpeed()
        link.answered(sentAt: 0, at: 0.155)
        link.answered(sentAt: 1, at: 1.12)
        link.answered(sentAt: 2, at: 2.12)
        link.answered(sentAt: 3, at: 3.16)
        for _ in 0..<5 { link.answered(sentAt: 4, at: 4.12) }
        link.answered(sentAt: 5, at: 5.12)
        XCTAssertEqual(link.isSlow, true, "not in a row, and five together are one trip")
        link.answered(sentAt: 6, at: 6.12)
        XCTAssertEqual(link.isSlow, false)
    }

    /// What may take the computer long, a call that ran out of time there, and whatever came while a long answer was
    /// on its way: quick, they prove a fast link; late, nothing.
    func testWhatMayTakeLongProvesNoSlowLink() async throws {
        await connect(answer: 0.03)
        for method in ["client.perform", "client.action", "client.key"] {
            for _ in 0..<3 { try await call(method, answeredAfter: 2) }
            XCTAssertFalse(control.linkIsSlow, method)
        }
        for _ in 0..<3 {
            let out = await send()
            await clock.advance(by: 2)
            await answer(out, with: #""error":{"code":"timeout","message":"","status":504}"#)
        }
        XCTAssertFalse(control.linkIsSlow, "timeouts")
        let long = await send(1, "block_creator.list")
        for _ in 0..<3 {
            let out = await send()
            await clock.advance(by: 2)
            await answer(out)
        }
        XCTAssertFalse(control.linkIsSlow, "behind a long answer")
        for _ in 0..<2 { try await call(answeredAfter: 2) }
        let behind = await send()
        await clock.advance(by: 2)
        await answer(long, with: #""payload":{"creators":"\#(String(repeating: "x", count: 5000))"}"#)
        await answer(behind)
        XCTAssertFalse(control.linkIsSlow, "it came right behind the long answer")
    }

    /// The server's welcome can be heard before the socket says that it took the hello.
    func testAWelcomeThatOvertookTheHellosSendStillProvesAFastLink() async {
        for (trip, slow) in [(0.02, false), (0.3, true)] {
            control.disconnect()
            path(cellular: false)
            path(cellular: true)
            let control = control!
            Task { @MainActor in try? await control.connect() }
            await pump()
            await clock.advance(by: trip)
            sockets.last.welcome()
            sockets.last.takeLastSend()
            await pump()
            XCTAssertEqual(control.linkIsSlow, slow, "\(trip)")
        }
    }

    // MARK: How many at once

    /// Sixty reads over `trip`, each answer taking `line` seconds of the link: the round trips they took.
    private func sixtyReads(trip: Double, line: Double) async -> (seconds: Double, widest: Int) {
        let control = control!, gate = gate(), socket = sockets.last
        let began = clock.now
        var seen = socket.sent.count, free = began
        let reads = Task { @MainActor in await gate.each(Array(0..<60)) { _ in _ = try? await control.call("server.version") } }
        var left = 60
        while left > 0 {
            await pump(60)
            for request in socket.sent[seen...] {
                free = max(free, clock.now.addingTimeInterval(trip - line)).addingTimeInterval(line)
                clock.after(free.timeIntervalSince(clock.now)) { left -= 1; self.answer(request) }
            }
            seen = socket.sent.count
            await clock.advance(by: 0.01)
        }
        await reads.value
        control.onCallWidth = nil
        return (clock.now.timeIntervalSince(began), gate.peak)
    }

    /// 3G, 200 ms and answers of 200 bytes: four at a time took 15 round trips.
    func testASlowLinkThatCarriesMoreTakesSixteenAtOnce() async {
        await connect(answer: 0.2)
        XCTAssertEqual(control.callWidth, 4, "a new connection has shown nothing")
        let r = await sixtyReads(trip: 0.2, line: 0.002)
        XCTAssertEqual(r.widest, 16)
        XCTAssertLessThan(r.seconds, 7 * 0.2)
    }

    /// One bar: a status of 1 KB holds the line for an eighth of a second.
    func testAThinLinkStaysNarrow() async {
        await connect(answer: 0.2)
        let r = await sixtyReads(trip: 0.2, line: 0.125)
        XCTAssertEqual(r.widest, 4)
    }

    /// Nothing but the gate's own reads shows what the link takes, and only all of them together: seven calls may
    /// still wait for the computer as the eighth is answered.
    func testTheWidthDoublesOnceAWholeWindowIsBackInTime() async {
        await connect(answer: 0.2)
        let gate = gate()
        let others = await send(7, "client.perform") + send(8, "com.superlogical.terminal.write")
        let reads = await send(4, through: gate)
        await clock.advance(by: 0.2)
        await answer(others.suffix(8))
        XCTAssertEqual(control.callWidth, 4, "none of them went through the gate")
        await answer(reads.prefix(3))
        XCTAssertEqual(control.callWidth, 4)
        await answer(reads.suffix(1))
        XCTAssertEqual(control.callWidth, 8)
        for _ in 0..<12 {
            let one = await send(1, through: gate)
            await clock.advance(by: 0.2)
            await answer(one)
        }
        XCTAssertEqual(control.callWidth, 8, "one after the other shows nothing")
        let elsewhere = await send(8, through: CallGate(limit: 8))
        await clock.advance(by: 0.2)
        await answer(elsewhere)
        XCTAssertEqual(control.callWidth, 8, "another gate's reads")
        let long = await send(8, "block_creator.list", through: gate)
        await clock.advance(by: 0.2)
        await answer(long)
        XCTAssertEqual(control.callWidth, 8, "calls that answer at length")
    }

    /// Each burst that waits behind itself halves the width once, down to four.
    func testAReadThatWaitedHalvesTheWidthOnceForItsBurst() async {
        await connect(answer: 0.2)
        _ = await sixtyReads(trip: 0.2, line: 0.002)
        let gate = gate()
        for width in [8, 4, 4] {
            let reads = await send(control.callWidth, through: gate)
            await clock.advance(by: 0.2)
            await answer(reads.prefix(1))
            await clock.advance(by: 0.2)
            await answer(reads.dropFirst())
            XCTAssertEqual(control.callWidth, width)
        }
    }

    /// A window with a large answer, or behind one or a call that may answer at length, shows nothing, late or not.
    func testAWindowWithOrBehindALargeAnswerSaysNothingOfTheWidth() async {
        await connect(answer: 0.2)
        _ = await sixtyReads(trip: 0.2, line: 0.002)
        let gate = gate()
        // Down to eight, where it can go both ways.
        let reads = await send(16, through: gate)
        await clock.advance(by: 0.2)
        await answer(reads.prefix(1))
        await clock.advance(by: 0.2)
        await answer(reads.dropFirst())
        XCTAssertEqual(control.callWidth, 8)
        let large = #""payload":{"x":"\#(String(repeating: "x", count: 5000))"}"#
        for late in [0, 0.5] {
            let within = await send(8, through: gate)
            await clock.advance(by: 0.2)
            await answer(within.prefix(7))
            await clock.advance(by: late)
            await answer(within.suffix(1), with: large)
            XCTAssertEqual(control.callWidth, 8, "its last answer is large, \(late) s late")

            let other = await send(), behind = await send(8, through: gate)
            await clock.advance(by: 0.2)
            await answer(behind.prefix(1))
            await clock.advance(by: late)
            await answer(other, with: large)
            await answer(behind.dropFirst())
            XCTAssertEqual(control.callWidth, 8, "behind a large answer, \(late) s late")

            let long = await send(1, "block_creator.list"), beside = await send(8, through: gate)
            await clock.advance(by: 0.2)
            await answer(beside.prefix(1))
            await clock.advance(by: late)
            await answer(beside.dropFirst())
            XCTAssertEqual(control.callWidth, 8, "beside a long call, \(late) s late")
            await answer(long)
        }
    }

    /// The connection was fast, or quicker than it is now: what counts is how a window's answers come back together.
    func testALinkWhoseTripsGrewLongerStillShowsWhatItTakes() async throws {
        await connect(answer: 0.02)
        for _ in 0..<3 { try await call(answeredAfter: 2.6) }
        XCTAssertEqual(control.callWidth, 4)
        for trip in [0.2, 0.4] {
            let r = await sixtyReads(trip: trip, line: 0.002)
            XCTAssertEqual(r.widest, 16, "\(trip)")
            XCTAssertEqual(control.callWidth, 16, "\(trip)")
        }
    }

    /// Calls of a sync that began on Wi-Fi are out as the phone goes to cellular.
    func testWhatWasOutOnAnotherRouteShowsNothing() async {
        path(cellular: false)
        await connect(answer: 0.2)
        let gate = gate()
        let old = await send(4, through: gate)
        path(cellular: true)
        let new = await send(1)
        await clock.advance(by: 0.2)
        await answer(new + old)
        XCTAssertEqual(control.callWidth, 4)
    }

    func testTheWidthIsTheConnectionsAndAFastLinkHasItAll() async throws {
        path(cellular: false)
        await connect(answer: 0.2)
        _ = await sixtyReads(trip: 0.2, line: 0.002)
        XCTAssertEqual(control.callWidth, 16)
        path(cellular: true)
        XCTAssertEqual(control.callWidth, 4, "another route")
        var told: [Int] = []
        control.onCallWidth = { told.append($0) }
        try await call(answeredAfter: 0.02)
        XCTAssertEqual(told, [16], "fast: told in the same turn")
    }
}
