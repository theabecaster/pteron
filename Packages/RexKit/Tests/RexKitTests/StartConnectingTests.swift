import XCTest
@testable import RexKit

/// An attempt that nobody waits for (`RexControl.startConnecting`): its socket opens in the caller's turn, and all
/// that ends or moves an attempt does so without anyone waiting. No real time passes.
@MainActor
final class StartConnectingTests: XCTestCase {
    private var clock: FakeControlClock!
    private var sockets: FakeControlSockets!
    private var governor: ReconnectGovernor!
    private var control: RexControl!

    override func setUp() async throws {
        clock = FakeControlClock()
        clock.yields = 40
        sockets = FakeControlSockets()
        var policy = ReconnectPolicy()
        policy.fullJitterFirst = false
        policy.jitter = 0
        governor = ReconnectGovernor(policy: policy)
        control = make(sockets)
    }

    override func tearDown() async throws {
        control.disconnect()
        await pump()
        control = nil
    }

    private func make(_ sockets: FakeControlSockets) -> RexControl {
        RexControl(address: "https://desk.example.ts.net", client: ClientInfo(name: "test", version: "0", label: "test"),
                   clock: clock, transport: sockets, governor: governor, random: { 0.5 })
    }

    func testTheHelloIsSentWhenItReturns() async {
        control.startConnecting()
        XCTAssertEqual(sockets.count, 1)
        XCTAssertTrue(sockets.last.resumed)
        XCTAssertEqual(sockets.last.sent.count, 1)
        XCTAssertTrue(sockets.last.sentHello)
        XCTAssertEqual(control.state, .connecting)
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
        XCTAssertEqual(sockets.count, 1)
    }

    func testDisconnectedInTheSameTurnItIsOver() async {
        control.startConnecting()
        control.disconnect()
        XCTAssertEqual(sockets.last.closedWith, .normalClosure)
        sockets.last.welcome()
        await clock.advance(by: 60)
        XCTAssertEqual(control.state, .idle)
        XCTAssertEqual(sockets.count, 1)
    }

    /// Whoever hears that it connects may end it, before there is a socket.
    func testEndedByWhoHearsOfItItOpensNothing() async {
        control.onStateChange = { [unowned self] in if $0 == .connecting { control.disconnect() } }
        control.startConnecting()
        XCTAssertEqual(sockets.count, 0)
        XCTAssertEqual(control.state, .idle)
        await clock.advance(by: 60)
        XCTAssertEqual(sockets.count, 0)
    }

    func testAnAttemptWithNoAnswerEndsAtItsDeadlineAndIsMadeAgain() async {
        control.startConnecting()
        await clock.advance(by: control.policy.connectDeadline(expensive: false) + 0.1)
        XCTAssertTrue(sockets.all[0].cancelled)
        XCTAssertTrue(control.failedNow)
        for _ in 0..<900 where sockets.count == 1 { await clock.advance(by: 1) }
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
    }

    /// The path is reported after the dial: the attempt gets that path's deadline, on the socket it has.
    func testCellularReportedAfterTheDialGivesItsLongerDeadline() async {
        let plain = control.policy.connectDeadline(expensive: false), long = control.policy.connectDeadline(expensive: true)
        control.startConnecting()
        control.pathChanged(satisfied: true, expensive: true, interfaceChanged: false)
        await clock.advance(by: plain + 0.1)
        await clock.advance(by: long - plain - 0.2)
        XCTAssertEqual(control.state, .connecting)
        XCTAssertFalse(sockets.last.cancelled)
        await clock.advance(by: 0.2)
        XCTAssertTrue(sockets.all[0].cancelled)
        XCTAssertTrue(control.failedNow)
    }

    func testAChangeOfRouteMovesItToANewSocket() async {
        control.startConnecting()
        await clock.advance(by: 2)
        control.pathChanged(satisfied: true, expensive: true, interfaceChanged: true)
        await pump()
        XCTAssertEqual(sockets.count, 2)
        XCTAssertTrue(sockets.all[0].cancelled)
        XCTAssertTrue(sockets.last.sentHello)
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
    }

    /// The same when the attempt says again that it connects, for the new socket of a changed route.
    func testEndedByWhoHearsOfItsNewSocketItOpensNone() async {
        control.startConnecting()
        control.onStateChange = { [unowned self] in if $0 == .connecting { control.disconnect() } }
        control.pathChanged(satisfied: true, expensive: true, interfaceChanged: true)
        await pump()
        XCTAssertEqual(sockets.count, 1)
        XCTAssertEqual(control.state, .idle)
        await clock.advance(by: 60)
        XCTAssertEqual(sockets.count, 1)
    }

    /// The rules for when a computer may be dialled are `connect()`'s.
    func testNothingIsDialledThatMayNotBe() async {
        // Only the person can mend it (over SSH).
        let mend = FakeControlSockets()
        mend.standstill = URLError(.userAuthenticationRequired)
        let other = make(mend)
        other.startConnecting()
        XCTAssertEqual(mend.count, 0)
        XCTAssertTrue(other.retryStopped)
        other.disconnect()

        // The breaker is open: every computer of the tailnet was silent.
        let silent = (0..<3).map { _ in make(FakeControlSockets()) }
        for c in silent { c.startConnecting() }
        while !governor.breakerOpen, clock.now.timeIntervalSinceReferenceDate < 600 { await clock.advance(by: 1) }
        XCTAssertTrue(governor.breakerOpen)
        control.startConnecting()
        XCTAssertEqual(sockets.count, 0)
        XCTAssertTrue(control.isHeld)
        for c in silent { c.disconnect() }
    }
}
