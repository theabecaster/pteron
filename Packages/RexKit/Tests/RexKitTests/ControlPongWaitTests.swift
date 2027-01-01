import XCTest
@testable import RexKit

/// How long the control connection waits for a pong while the computer's bytes come on other
/// sockets, or a large reply is out. The clock and the sockets are moved by hand.
@MainActor
final class ControlPongWaitTests: XCTestCase {
    /// The fake sockets, with a count of what the data and tunnel sockets hear.
    private final class Sockets: RexTransport {
        let control = FakeControlSockets()
        var heard: UInt64 = 0
        var heardElsewhere: UInt64 = 0
        var pongsElsewhere: UInt64 = 0

        func controlSocket() -> any ControlSocket { control.controlSocket() }
        func dataSocket(_ subprotocol: String) -> any StreamSocket { control.dataSocket(subprotocol) }
        func tunnelSession(handshakeDeadline: @escaping @MainActor @Sendable () -> Double,
                           gate: @escaping @MainActor @Sendable () -> Bool) -> TunnelSession? { nil }
        func finish(closing: (any ControlSocket)?) { control.finish(closing: closing) }
    }

    private var clock: FakeControlClock!
    private var sockets: Sockets!
    private var control: RexControl!
    private var retries: [Double] = []

    override func setUp() async throws { await start() }

    override func tearDown() async throws { await end() }

    private func start(cellular: Bool = false, shared: Bool = false) async {
        clock = FakeControlClock()
        clock.yields = 20
        sockets = Sockets()
        if shared { sockets.heard = 1 }
        retries = []
        control = RexControl(address: "https://desk.example.ts.net", client: ClientInfo(name: "test", version: "0", label: "test"),
                             clock: clock, transport: sockets, random: { 0.5 })
        control.onRetryScheduled = { [unowned self] in retries.append($0) }
        let connecting = Task { @MainActor [control] in try? await control!.connect() }
        await pump()
        sockets.control.last.welcome()
        await connecting.value
        control.pathChanged(satisfied: true, expensive: cellular, interfaceChanged: false)
    }

    private func end() async {
        control.disconnect()
        await pump()
    }

    /// Seconds until the connection is given up, in steps of 0.5 s; `each` runs before each step
    /// with the seconds so far.
    private func secondsToDrop(_ each: (Double) -> Void = { _ in }) async -> Double {
        var t = 0.0
        while control.state == .connected, t < 200 {
            each(t)
            await clock.advance(by: 0.5)
            t += 0.5
        }
        return t
    }

    // MARK: An ordinary ping

    func testBytesOnOtherSocketsRenewTheWaitUpToThirtySecondsAndDontPutOffThePing() async {
        // The keepalive asks after 30 s of silence on the control socket, whatever a pane hears.
        for _ in 0..<60 {
            XCTAssertEqual(sockets.control.last.pings, 0)
            sockets.heardElsewhere += 1
            await clock.advance(by: 0.5)
        }
        let socket = sockets.control.last
        XCTAssertEqual(socket.pings, 1)
        let took = await secondsToDrop { _ in sockets.heardElsewhere += 1 }
        XCTAssertEqual(took, 30)
        XCTAssertEqual(socket.pings, 1)
        XCTAssertFalse(socket.cancelled, "kept until the next welcome (KeptControlTests)")
        XCTAssertEqual(retries, [0.5], "then as at any drop")
    }

    func testAComputerThatFallsSilentIsFoundTenSecondsAfterItsLastByte() async {
        for (cellular, deadline) in [(false, 10.0), (true, 20.0)] {
            await end()
            await start(cellular: cellular)
            control.checkLiveness()
            let took = await secondsToDrop { t in if t < 6 { sockets.heardElsewhere += 1 } }
            XCTAssertGreaterThanOrEqual(took, 5.5 + deadline)
            XCTAssertLessThanOrEqual(took, 5.5 + deadline + 2.5)
        }
    }

    func testAWholeMessageOnTheControlSocketRenewsTheWait() async {
        control.checkLiveness()
        let took = await secondsToDrop { t in
            if t == 9 { sockets.control.last.deliver(#"{"type":"event","seq":1,"payload":{}}"#) }
        }
        XCTAssertEqual(took, 20)
    }

    /// The moment the streams are told: once the plain deadline passed, for an ordinary ping alone.
    func testAPingIsLateFromItsPlainDeadlineOn() {
        for (kind, deadline, late) in [(PongWait.Kind.ordinary, 10.0, 10.0), (.ordinary, 20, 20), (.ordinary, 7, 7),
                                       (.shared, 10, nil), (.atReturn, 2.5, nil)] as [(PongWait.Kind, Double, Double?)] {
            var wait = PongWait(kind, deadline: deadline, policy: .standard)
            var t = 0.0, first: Double?
            while let step = wait.next(longCall: false) {
                if wait.isLate, first == nil { first = t }
                t += step
                _ = wait.looked(after: step, heard: true)
            }
            XCTAssertEqual(first, late, "\(kind) \(deadline)")
        }
    }

    // MARK: The return

    func testAtAReturnAStuckConnectionBesideABusyPaneIsGivenUpAtTenSecondsAndTriedAtOnce() async {
        control.wake()
        let took = await secondsToDrop { _ in sockets.heardElsewhere += 1 }
        XCTAssertEqual(took, 10)
        XCTAssertEqual(retries, [0])
        XCTAssertEqual(sockets.control.count, 2)
    }

    func testBytesFromBeforeTheSuspensionDontRenewTheReturnsWait() async {
        for (cellular, deadline) in [(false, 2.5), (true, 5.0)] {
            await end()
            await start(cellular: cellular)
            control.wake()
            let took = await secondsToDrop { t in if t < 1 { sockets.heardElsewhere += 5 } }
            XCTAssertEqual(took, deadline)
            XCTAssertEqual(retries, [0])
            XCTAssertEqual(sockets.control.count, 2)
        }
    }

    /// A pane's ping leaves before the control connection's, so its pong can come early.
    func testAPanesPongInTheFirstSecondRenewsTheReturnsWait() async {
        control.wake()
        let took = await secondsToDrop { t in
            if t == 0.5 {
                sockets.heardElsewhere += 1
                sockets.pongsElsewhere += 1
            }
        }
        XCTAssertEqual(took, 3.5)
        XCTAssertEqual(retries, [0])
    }

    func testAPongThatMayHaveLainInTheSocketIsNoFreshOne() {
        let arrivals = ArrivalCount()
        arrivals.pong(after: .seconds(1))
        arrivals.pong(after: .seconds(60))
        arrivals.message()
        XCTAssertEqual([arrivals.value, arrivals.freshPongs], [3, 1])
    }

    func testAPongThatIsLateAtAReturnKeepsTheConnectionAndGivesTheVerdict() async {
        control.enteredBackground()
        control.wake()
        for _ in 0..<12 {
            sockets.heardElsewhere += 1
            await clock.advance(by: 0.5)
        }
        XCTAssertTrue(control.holdsData)
        sockets.control.last.answerPing()
        await pump()
        XCTAssertFalse(control.holdsData)
        await clock.advance(by: 20)
        XCTAssertEqual(control.state, .connected)
        XCTAssertEqual(sockets.control.count, 1)
    }

    // MARK: A large reply

    func testAPingAllowsThirtySecondsOfSilenceWhileALargeReplyIsOut() async {
        for (cellular, asks) in [(false, 5.0), (true, 10.0)] {
            await end()
            await start(cellular: cellular)
            let call = Task { @MainActor [control] in _ = try? await control!.call("block_creator.list") }
            await pump()
            let took = await secondsToDrop()
            XCTAssertEqual(took, asks + 30)
            _ = await call.value
        }
    }

    func testAPingWaitsSixtySecondsInAllBesideALargeReplyAndNotForItAtAReturn() async {
        let call = Task { @MainActor [control] in _ = try? await control!.call("block_creator.list") }
        await pump()
        control.checkLiveness()
        let took = await secondsToDrop { _ in sockets.heardElsewhere += 1 }
        XCTAssertEqual(took, 60)
        _ = await call.value

        await end()
        await start()
        let other = Task { @MainActor [control] in _ = try? await control!.call("block_creator.list") }
        await pump()
        control.wake()
        let returned = await secondsToDrop()
        XCTAssertEqual(returned, 2.5)
        _ = await other.value
    }

    /// The reply lands past the ordinary 30 s with the pong right behind it.
    func testTheArrivalOfALargeReplyDoesNotEndTheWait() async {
        let call = Task { @MainActor [control] in _ = try? await control!.call("block_creator.list") }
        await pump()
        control.checkLiveness()
        for _ in 0..<44 {
            sockets.heardElsewhere += 1
            await clock.advance(by: 1)
        }
        sockets.control.last.deliver(#"{"type":"response","id":"1","payload":{}}"#)
        _ = await call.value
        await clock.advance(by: 3)
        XCTAssertEqual(control.state, .connected)
        sockets.control.last.answerPing()
        await clock.advance(by: 20)
        XCTAssertEqual(control.state, .connected)
    }

    func testOverASharedConnectionALargeReplyAllowsNoMoreSilence() async {
        await end()
        await start(shared: true)
        let call = Task { @MainActor [control] in _ = try? await control!.call("block_creator.list") }
        await pump()
        control.checkLiveness()
        let took = await secondsToDrop()
        XCTAssertEqual(took, 10)
        _ = await call.value
    }

    // MARK: What the real transport counts

    func testTheRealTransportCountsMessagesAndPongsOfDataAndTunnelSockets() async throws {
        let server = try FakeRexServer()
        let address = try await server.start()
        defer { server.stop() }
        let real = RexControl(address: address, client: ClientInfo(name: "test", version: "0", label: "test"))
        try await real.connect()
        defer { real.invalidate() }
        let transport = try XCTUnwrap(real.transport)
        server.send(event: "one")
        try await real.ping()
        XCTAssertEqual(transport.heardElsewhere, 0, "the control socket's own don't count")

        let socket = try real.openDataSocket(subprotocol: BytesStream.subprotocol)
        try await socket.ping()
        XCTAssertEqual([transport.heardElsewhere, transport.pongsElsewhere], [1, 1])
        server.send(event: "two")
        _ = try await socket.receive()
        XCTAssertEqual([transport.heardElsewhere, transport.pongsElsewhere], [2, 1])
        socket.abort()

        // Its first message is no welcome, so the connection fails; the message counts all the same.
        let tunnel = try XCTUnwrap(real.makeTunnelSession())
        defer { tunnel.invalidate() }
        let opening = Task { try? await tunnel.open(ticket: "AAECAwQFBgcICQoLDA0ODw") }
        for _ in 0..<100 where transport.heardElsewhere == 2 {
            server.send(event: "three")
            try await Task.sleep(for: .milliseconds(50))
        }
        _ = await opening.value
        XCTAssertGreaterThan(transport.heardElsewhere, 2)
    }
}
