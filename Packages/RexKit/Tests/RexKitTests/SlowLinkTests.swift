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
        path(cellular: true, settled: true)
        await clock.advance(by: 0.03)
        sockets.last.answerPing()
        await pump()
        XCTAssertFalse(control.linkIsSlow, "5G")
        path(cellular: true, settled: true)
        XCTAssertFalse(control.linkIsSlow)
        await clock.advance(by: 0.3)
        sockets.last.answerPing()
        await pump()
        XCTAssertTrue(control.linkIsSlow)
    }

    /// A ping that was out as the route changed says nothing about the new one: the next one does.
    func testAPingThatWasOutLeavesTheMeasureToTheNext() async {
        for slow in [true, false] {
            await connect(answer: slow ? 0.02 : 0.4)
            control.checkLiveness()
            await clock.advance(by: 0.01)
            let pings = sockets.last.pings
            control.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
            await clock.advance(by: slow ? 0.02 : 0.3)
            sockets.last.answerPing()
            await pump()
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
        for i in 0..<48 { link.answered(sentAt: 1, at: 7 + Double(i) / 1000, out: i + 1) }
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

    // MARK: How many at once

    /// Sixty reads over `trip`, each answer taking `line` seconds of the link: the round trips they took.
    private func sixtyReads(trip: Double, line: Double) async -> (seconds: Double, widest: Int) {
        let control = control!, gate = CallGate(limit: control.callWidth), socket = sockets.last
        control.onCallWidth = { gate.limit = $0 }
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
        XCTAssertLessThanOrEqual(r.widest, 6)
    }

    func testTheWidthIsTheConnectionsAndAFastLinkHasItAll() async throws {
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
