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

    func testOnlyAWelcomeOfThisProtocolIsTakenOver() async {
        var made = 0
        for named in [#""protocol":"rex.control.v2","#, "", #""protocol":1,"#] {
            made += 1
            sockets.last.deliver(#"{"type":"welcome",\#(named)"api_revision":90,"client":{"id":"client:x","reconnect_token":"x"}}"#)
            await pump()
            XCTAssertFalse(states.contains(.connected), named)
            XCTAssertNil(control.clientID, named)
            XCTAssertNotEqual(control.negotiatedRevision, 90, named)
            XCTAssertEqual(sockets.last.sent.count, 1, "nothing but the hello: \(named)")
            XCTAssertTrue(sockets.last.cancelled, named)
            XCTAssertEqual(sockets.count, made, "the next attempt waits as after any other failed one: \(named)")
            for _ in 0..<900 where sockets.count == made { await clock.advance(by: 1) }
        }
        XCTAssertGreaterThan(clock.now.timeIntervalSinceReferenceDate, 9)
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
    }

    /// What names the client belongs to one welcome.
    func testAWelcomeThatNamesNoClientLeavesNoneFromBefore() async {
        for client in ["", #","client":{"id":""}"#] {
            sockets.last.welcome()
            await pump()
            XCTAssertEqual(control.clientID, "client:test")
            await reconnect()
            sockets.last.deliver(#"{"type":"welcome","protocol":"rex.control.v1"\#(client)}"#)
            await pump()
            XCTAssertEqual(control.state, .connected)
            XCTAssertNil(control.clientID, client)
            let made = sockets.count
            await reconnect()
            XCTAssertEqual(sockets.count, made + 1)
            XCTAssertFalse(sockets.last.sent[0].contains("reconnect_token"), "its token went with it")
        }
    }

    /// The connection is lost and the next attempt has sent its hello.
    private func reconnect() async {
        let made = sockets.count
        sockets.last.failReceive()
        await pump()
        for _ in 0..<900 where sockets.count == made { await clock.advance(by: 1) }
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
        control.refusal = Self.refusal
        control.startOver()
        XCTAssertEqual(sockets.last.closedWith, .normalClosure)
        XCTAssertNotEqual(control.state, .connected)
        await clock.advance(by: 0.5)
        XCTAssertEqual(sockets.count, 1, "not at once")
        await clock.advance(by: 1)
        XCTAssertEqual(sockets.count, 2)
        let hello = try XCTUnwrap(sockets.last.sent.first)
        XCTAssertTrue(hello.contains("hello"))
        XCTAssertFalse(hello.contains("reconnect_token"), hello)
        XCTAssertEqual(control.clientGeneration, client + 1, "a pane's stream of the old client is over")
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
        XCTAssertNil(control.refusal, "that was the other client's")
    }

    /// A refusal that leaves the connection up: what the client has goes on, and nothing after it does.
    func testARefusedClientIsNotGoneOnWithAfterADrop() async {
        sockets.last.welcome(token: "old")
        await pump()
        let client = control.clientGeneration
        control.refusal = Self.refusal
        await pump()
        XCTAssertEqual(control.state, .connected)
        XCTAssertEqual(control.clientGeneration, client)
        await reconnect()
        XCTAssertFalse(sockets.last.sent[0].contains("reconnect_token"))
        XCTAssertEqual(control.clientGeneration, client + 1)
    }

    /// The welcomes as Rex 1.0.1 (revision 31) sent them to a token it knew and to one it didn't, as its API page
    /// has them, and as a server that can't go on with a client does. What was attached lasts as long as the client.
    func testAContinuedClientIsKnownFromItsWelcome() async throws {
        func welcome(_ rest: String) -> String {
            #"{"type":"welcome","protocol":"rex.control.v1","limits":{"max_message_bytes":1048576}\#(rest),"api_revision":31,"api_server_revision":31}"#
        }
        let first = welcome(#","client":{"id":"client:1","reconnect_token":"a"}"#)
        let cases: [(why: String, rest: String, goesOn: Bool, newClient: Bool)] = [
            ("continued", #","client":{"id":"client:1","reconnect_token":"b","resumed":true}"#, true, false),
            ("refused by 1.0.1", #","client":{"id":"client:2","reconnect_token":"b"}"#, false, true),
            ("refused as the page says", #","client":{"id":"client:2","reconnect_token":"b","resumed":false}"#, false, true),
            ("no client named", "", false, false),
            ("the word beside the client", #","resumed":true,"client":{"id":"client:1","reconnect_token":"b"}"#, false, false),
        ]
        for c in cases {
            control.disconnect()
            control = RexControl(address: "https://desk.example.ts.net", client: ClientInfo(name: "test", version: "0", label: "test"),
                                 clock: clock, transport: sockets, random: { 0.5 })
            let control = control!
            Task { @MainActor in try? await control.connect() }
            await pump()
            sockets.last.deliver(first)
            await pump()
            XCTAssertFalse(control.continuesClient, c.why)
            control.attachWaits.attach(["session:1"])
            await reconnect()
            XCTAssertTrue(sockets.last.sent[0].contains(#""reconnect_token":"a""#), c.why)
            sockets.last.deliver(welcome(c.rest))
            await pump()
            XCTAssertEqual(control.state, .connected, c.why)
            XCTAssertEqual(control.continuesClient, c.goesOn, c.why)
            XCTAssertEqual(control.clientGeneration, c.newClient ? 1 : 0, c.why)
            XCTAssertEqual(control.attachWaits.mayCall("session:1"), c.goesOn, c.why)
        }
    }

    func testAFinalRefusalIsTriedAgainOnlyWhenThePersonAsks() async {
        sockets.last.welcome()
        await pump()
        control.refusal = Self.refusal
        control.startOver(final: true)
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
        control.refusal = Self.refusal
        control.startOver()
        await clock.advance(by: 5)
        XCTAssertEqual(control.state, .idle)
        XCTAssertEqual(sockets.count, 1)
    }
}
