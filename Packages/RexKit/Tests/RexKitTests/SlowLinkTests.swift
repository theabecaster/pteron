import XCTest
@testable import RexKit

/// What makes a link slow (`RexControl.linkIsSlow`), and what clears it. No real time passes.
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

    private func call(answeredAfter seconds: Double) async throws {
        let control = control!
        let call = Task { @MainActor in _ = try await control.call("session.list") }
        await pump()
        await clock.advance(by: seconds)
        let request = try XCTUnwrap(sockets.last.sent.last.flatMap { JSONCodec.decode($0) })
        sockets.last.deliver(#"{"type":"response","id":"\#(request.str("id") ?? "")","payload":{}}"#)
        try await call.value
    }

    func testTheHellosAnswerSaysWhetherALinkIsSlow() async {
        XCTAssertFalse(control.linkIsSlow, "nothing is known before the first welcome")
        await connect(answer: 0.099)
        XCTAssertFalse(control.linkIsSlow)
        control.disconnect()
        await connect(answer: 0.1)
        XCTAssertTrue(control.linkIsSlow)
    }

    func testTheSocketsSetupDoesNotCount() async {
        await connect(setup: 3, answer: 0.02)
        XCTAssertFalse(control.linkIsSlow)
    }

    func testAFastAnswerLaterClearsItAndASlowOneSetsNothing() async throws {
        await connect(answer: 0.4)
        try await call(answeredAfter: 0.3)
        XCTAssertTrue(control.linkIsSlow)
        try await call(answeredAfter: 0.02)
        XCTAssertFalse(control.linkIsSlow, "the first packet was late, the link is fast")
        try await call(answeredAfter: 0.5)
        XCTAssertFalse(control.linkIsSlow, "a call may take the server long")
    }

    func testCellularIsSlowHoweverFastItAnswers() async throws {
        control.pathChanged(satisfied: true, expensive: true, interfaceChanged: false)
        await connect(answer: 0.01)
        try await call(answeredAfter: 0.01)
        XCTAssertTrue(control.linkIsSlow)
        control.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
        XCTAssertFalse(control.linkIsSlow)
    }

    /// The ping that asks whether the connection survived a change of route measures the new one.
    func testAnotherRouteIsMeasuredByItsPing() async {
        await connect(answer: 0.4)
        control.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
        XCTAssertTrue(control.linkIsSlow, "nothing says the new route is faster yet")
        await clock.advance(by: 0.02)
        sockets.last.answerPing()
        await pump()
        XCTAssertFalse(control.linkIsSlow)
        control.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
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
}
