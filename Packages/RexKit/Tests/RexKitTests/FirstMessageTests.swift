import XCTest
@testable import RexKit

/// What makes a connection usable, and what a refused first call does to it. No real time passes.
@MainActor
final class FirstMessageTests: XCTestCase {
    private var clock: FakeControlClock!
    private var sockets: FakeControlSockets!
    private var control: RexControl!
    private var states: [RexControl.State] = []

    override func setUp() async throws {
        clock = FakeControlClock()
        clock.yields = 40
        sockets = FakeControlSockets()
        var policy = ReconnectPolicy()
        policy.fullJitterFirst = false
        policy.jitter = 0
        control = RexControl(address: "https://desk.example.ts.net", client: ClientInfo(name: "test", version: "0", label: "test"),
                             clock: clock, transport: sockets, governor: ReconnectGovernor(policy: policy), random: { 0.5 })
        states = []
        control.onStateChange = { [unowned self] in states.append($0) }
        let control = control!
        Task { @MainActor in try? await control.connect() }
        await pump()
    }

    override func tearDown() async throws {
        control.disconnect()
        await pump()
        control = nil
    }

    func testAWelcomeOfAnotherProtocolIsNotTakenOver() async {
        sockets.last.deliver(#"{"type":"welcome","protocol":"rex.control.v2","api_revision":90,"client":{"id":"client:x","reconnect_token":"x"}}"#)
        await pump()
        XCTAssertFalse(states.contains(.connected))
        XCTAssertNil(control.clientID)
        XCTAssertNotEqual(control.negotiatedRevision, 90)
        XCTAssertTrue(sockets.last.cancelled)
        XCTAssertEqual(sockets.count, 1)
        // The next attempt waits as after any other failed one: 10 s before the second.
        await clock.advance(by: 9)
        XCTAssertEqual(sockets.count, 1)
        await clock.advance(by: 1.5)
        XCTAssertEqual(sockets.count, 2)
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
    }

    func testNothingCountsBeforeTheWelcome() async {
        var events = 0
        control.onEvent = { _, _ in events += 1 }
        sockets.last.deliver(#"{"type":"event","seq":1,"payload":{"type":"session_created","payload":{}}}"#)
        await pump()
        XCTAssertEqual(events, 0)
        XCTAssertNotEqual(control.state, .connected)
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
    }

    func testARefusedFirstCallMakesTheConnectionAgainAfterTheUsualWait() async {
        sockets.last.welcome()
        await pump()
        control.reconnect(after: RexError(code: "too_large", message: "too large", status: 413))
        XCTAssertTrue(sockets.last.cancelled)
        XCTAssertNotEqual(control.state, .connected)
        await clock.advance(by: 0.5)
        XCTAssertEqual(sockets.count, 1, "not at once")
        await clock.advance(by: 1)
        XCTAssertEqual(sockets.count, 2)
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
    }

    func testOnlyALiveConnectionIsMadeAgain() async {
        control.disconnect()
        control.reconnect(after: RexError(code: "too_large", message: "too large", status: 413))
        await clock.advance(by: 5)
        XCTAssertEqual(control.state, .idle)
        XCTAssertEqual(sockets.count, 1)
    }
}
