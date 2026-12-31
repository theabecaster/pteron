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

    private static let refusal = RexError(code: "too_large", message: "too large", status: 413)

    /// Part of the call may have been carried out for the client, so none of it goes on.
    func testARefusedFirstCallIsMadeAgainByANewClientAfterTheUsualWait() async throws {
        sockets.last.welcome(token: "old")
        await pump()
        let client = control.clientGeneration
        control.startOver(after: Self.refusal, final: false)
        XCTAssertEqual(sockets.last.closedWith, .normalClosure)
        XCTAssertNotEqual(control.state, .connected)
        XCTAssertEqual(control.clientGeneration, client + 1, "a pane's stream of the old client is over")
        await clock.advance(by: 0.5)
        XCTAssertEqual(sockets.count, 1, "not at once")
        await clock.advance(by: 1)
        XCTAssertEqual(sockets.count, 2)
        let hello = try XCTUnwrap(sockets.last.sent.first)
        XCTAssertTrue(hello.contains("hello"))
        XCTAssertFalse(hello.contains("reconnect_token"), hello)
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
    }

    func testAFinalRefusalIsTriedAgainOnlyWhenThePersonAsks() async {
        sockets.last.welcome()
        await pump()
        control.startOver(after: Self.refusal, final: true)
        await clock.advance(by: 600)
        XCTAssertEqual(sockets.count, 1)
        control.tryAgain()
        await pump()
        XCTAssertEqual(sockets.count, 2)
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
    }

    /// What a new connection sends in the turn of its welcome goes ahead of whoever waited for it.
    func testACallMadeAsTheWelcomeCountsIsTheFirstRequest() async throws {
        let control = control!
        control.observeConnected { [unowned control] in _ = control.start("later", nil) { _ in }; return false }
        var first: RexControl.SentCall?
        control.onStateChange = { if $0 == .connected { first = control.callNow("session.bootstrap") } }
        XCTAssertEqual(sockets.last.sent.count, 1, "the hello alone")
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(sockets.last.sent.dropFirst().compactMap { JSONCodec.decode($0)?.str("method") }, ["session.bootstrap", "later"])
        let id = try XCTUnwrap(JSONCodec.decode(sockets.last.sent[1])?.str("id"))
        sockets.last.deliver(#"{"type":"response","id":"\#(id)","payload":{"client_id":"c"}}"#)
        await pump()
        let answer = try await control.answer(to: XCTUnwrap(first))
        XCTAssertEqual(answer.str("client_id"), "c")
    }

    func testACallMadeWithNoConnectionSaysItNeverLeft() async {
        control.disconnect()
        do {
            _ = try await control.answer(to: control.callNow("session.bootstrap"))
            XCTFail("nothing can answer")
        } catch {
            XCTAssertEqual((error as? RexError)?.neverSent, true)
        }
    }

    func testOnlyALiveConnectionIsMadeAgain() async {
        control.disconnect()
        control.startOver(after: Self.refusal, final: false)
        await clock.advance(by: 5)
        XCTAssertEqual(control.state, .idle)
        XCTAssertEqual(sockets.count, 1)
    }
}
