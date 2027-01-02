import XCTest
@testable import RexKit

/// Tabs and panes that the person opens on a computer that waits for its next attempt
/// (`AttemptTrigger.opened`): each goes past the floor and past nothing else. What is checked is
/// how many sockets are opened, and when, with a clock and sockets the test moves by hand.
@MainActor
final class OpenedTabTests: XCTestCase {
    private let policy = ReconnectPolicy.standard
    private var clock: FakeControlClock!
    private var governor: ReconnectGovernor!
    private var hosts: [Host] = []

    @MainActor
    final class Host {
        let control: RexControl
        let sockets = FakeControlSockets()
        var triggers: [AttemptTrigger] = []
        /// When each attempt began, in seconds on the test's clock.
        var began: [Double] = []

        init(_ n: Int, clock: FakeControlClock, governor: ReconnectGovernor) {
            control = RexControl(address: "https://host\(n).example.ts.net",
                                 client: ClientInfo(name: "test", version: "0", label: "test"),
                                 clock: clock, transport: sockets, governor: governor, random: { 0.5 })
            control.onAttempt = { [unowned self] in
                triggers.append($0)
                began.append(clock.now.timeIntervalSinceReferenceDate)
            }
        }
    }

    override func setUp() async throws {
        clock = FakeControlClock()
        clock.yields = 40
        governor = ReconnectGovernor(policy: policy)
        hosts = []
    }

    override func tearDown() async throws {
        for h in hosts { h.control.disconnect() }
        await pump()
        hosts = []
    }

    /// `n` computers that are off, each asked for the first time now.
    private func launch(_ n: Int) async {
        hosts = (0..<n).map { Host($0, clock: clock, governor: governor) }
        for h in hosts { h.control.startConnecting() }
        await pump()
    }

    /// Nothing ever answers. `taps`: a tab is opened every three seconds, on one computer after the other.
    private func run(seconds: Int, taps: Bool) async {
        for s in 0..<seconds {
            if taps, s % 3 == 0 { hosts[s / 3 % hosts.count].control.kick(.opened) }
            await clock.advance(by: 1)
        }
    }

    private func assertAtMostTwoInAnyHundredSeconds(_ times: [Double], file: StaticString = #filePath, line: UInt = #line) {
        let times = times.sorted()
        for (i, t) in times.enumerated() {
            XCTAssertLessThanOrEqual(times[i...].prefix { $0 - t < policy.budgetWindow - 0.01 }.count, policy.budgetAttempts, "at \(t) s of \(times)",
                                     file: file, line: line)
        }
    }

    // MARK: Tapping about at computers that are off

    /// Fifteen minutes with and without tapping: the regular attempts are as many, each put off by what the two in
    /// 100 s ask and no more, and dormancy comes with the same five.
    func testTappingAboutNeitherAddsManySocketsNorMovesTheSchedule() async {
        var regular: [[Double]] = [], dormantAt: [Double] = []
        for taps in [false, true] {
            clock = FakeControlClock()
            clock.yields = 40
            governor = ReconnectGovernor(policy: policy)
            await launch(1)
            let h = hosts[0], start = h.began[0]
            h.control.onDormant = { [unowned self] in dormantAt.append(clock.now.timeIntervalSinceReferenceDate) }
            await run(seconds: 900, taps: taps)
            print("OPENED one computer, taps \(taps):", zip(h.began, h.triggers).map { "\(Int($0.0 - start)) \($0.1)" })
            XCTAssertEqual(h.sockets.count, h.began.count)
            XCTAssertEqual(h.triggers.filter { $0 == .opened }.count, taps ? policy.openedAttempts : 0)
            assertAtMostTwoInAnyHundredSeconds(h.began)
            XCTAssertTrue(h.control.dormant)
            regular.append(zip(h.began, h.triggers).filter { $0.1 != .opened }.map(\.0))
            h.control.disconnect()
        }
        XCTAssertEqual(regular[0].count, policy.dormantAfter)
        XCTAssertEqual(regular[1].count, policy.dormantAfter)
        for (plain, tapped) in zip(regular[0], regular[1]) {
            XCTAssertGreaterThanOrEqual(tapped, plain - 0.01)
            XCTAssertLessThanOrEqual(tapped - plain, policy.budgetWindow)
        }
        XCTAssertEqual(dormantAt.count, 2)
    }

    func testTenMinutesOfOpeningTabsOfTwoComputersThatAreOff() async {
        await launch(2)
        await run(seconds: 600, taps: true)
        for h in hosts {
            print("OPENED two computers:", zip(h.began, h.triggers).map { "\(Int($0.0)) \($0.1)" })
            XCTAssertLessThanOrEqual(h.triggers.filter { $0 == .opened }.count, policy.openedAttempts)
            assertAtMostTwoInAnyHundredSeconds(h.began)
        }
        // Each one's first attempt is outside what they share, as ever.
        assertAtMostTwoInAnyHundredSeconds(hosts.flatMap { $0.began.dropFirst() })
    }

    /// An attempt for an opened tab is under way as the regular one falls due: that one comes as soon as there is room.
    func testARegularAttemptThatFallsDueMeanwhileIsNotLost() async {
        await launch(1)
        let h = hosts[0]
        await clock.advance(by: 145)
        XCTAssertEqual(h.sockets.count, 2, "the third is due at 150 s")
        h.control.kick(.opened)
        await clock.advance(by: 54)
        XCTAssertEqual(h.triggers, [.first, .backoff, .opened, .backoff], "\(h.began)")
        XCTAssertEqual(h.began[3], 155, accuracy: 0.01, "as the one before it ended")
    }

    // MARK: What it is for

    /// The link is back while the next attempt is far away: a tab that is opened brings it.
    func testATabOpenedOnceTheLinkIsBackNeedNotWaitForTheFloor() async {
        await launch(1)
        let h = hosts[0]
        await clock.advance(by: 105)
        XCTAssertEqual(h.sockets.count, 2)
        h.control.kick(.opened)
        await pump()
        XCTAssertEqual(h.triggers, [.first, .backoff, .opened])
        h.sockets.last.welcome()
        await pump()
        XCTAssertEqual(h.control.state, .connected)
        // Only a welcome begins anew: the next episode has its own.
        h.sockets.last.failReceive()
        await clock.advance(by: 135)
        h.control.kick(.opened)
        await pump()
        XCTAssertEqual(h.triggers.last, .opened)
    }

    /// One that comes too soon is not forgotten: its attempt follows when there is room for it.
    func testATabOpenedTooSoonIsAskedForOnceThereIsRoom() async {
        await launch(1)
        let h = hosts[0]
        await clock.advance(by: 35)
        h.control.kick(.opened)
        await clock.advance(by: 64)
        XCTAssertEqual(h.sockets.count, 2)
        await clock.advance(by: 2)
        XCTAssertEqual(h.triggers, [.first, .backoff, .opened])
        XCTAssertEqual(h.began[2], policy.budgetWindow, accuracy: 0.01)
    }

    /// It fails as if it had not been made, and the regular attempt after it comes when it would have.
    func testItsSilenceDoesNotCountTowardDormant() async {
        await launch(1)
        let h = hosts[0]
        await clock.advance(by: 105)
        h.control.kick(.opened)
        await clock.advance(by: 15)
        XCTAssertEqual(h.sockets.count, 3)
        XCTAssertEqual(h.control.tunnelFact, .unanswered)
        XCTAssertFalse(h.control.dormant)
        await clock.advance(by: 31)
        XCTAssertEqual(h.triggers, [.first, .backoff, .opened, .backoff])
        XCTAssertEqual(h.began[3], 150, accuracy: 0.01, "the regular one keeps its time")
    }

    // MARK: What it doesn't pass

    func testADormantComputerKeepsItsTurn() async {
        await launch(1)
        let h = hosts[0]
        await run(seconds: 900, taps: false)
        XCTAssertTrue(h.control.dormant)
        let n = h.sockets.count, last = h.began[n - 1]
        while h.sockets.count == n, clock.now.timeIntervalSinceReferenceDate < 1600 { await run(seconds: 6, taps: true) }
        XCTAssertEqual(h.triggers.last, .backoff)
        XCTAssertEqual(h.began[n] - last, policy.connectDeadline + policy.dormantInterval, accuracy: 0.01, "neither sooner nor later for the taps")
    }

    func testAHeldComputerWaitsForItsTurn() async {
        await launch(2)
        await clock.advance(by: 11)
        XCTAssertTrue(governor.breakerOpen)
        guard let held = hosts.first(where: { $0.control.isHeld }) else { return XCTFail("none is held") }
        let n = held.sockets.count
        for _ in 0..<5 { held.control.kick(.opened); await pump() }
        XCTAssertEqual(held.sockets.count, n)
        XCTAssertTrue(held.control.isHeld)
    }

    func testAStoppedComputerStaysStopped() async {
        await launch(1)
        let h = hosts[0]
        h.sockets.last.closeCode = .init(rawValue: 4401) ?? .policyViolation
        h.sockets.last.failReceive()
        await pump()
        XCTAssertTrue(h.control.retryStopped)
        await run(seconds: 200, taps: true)
        XCTAssertEqual(h.sockets.count, 1)
    }

    func testNothingIsOpenedWithoutAPathInTheBackgroundOrBesideAnAttempt() async {
        await launch(1)
        let h = hosts[0]
        h.control.kick(.opened)
        await pump()
        XCTAssertEqual(h.sockets.count, 1, "an attempt is under way")
        XCTAssertFalse(h.sockets.last.cancelled)
        await clock.advance(by: 105)
        h.control.pathChanged(satisfied: false, expensive: false, interfaceChanged: false)
        h.control.kick(.opened)
        await pump()
        XCTAssertEqual(h.sockets.count, 2, "no path")
        h.control.pathChanged(satisfied: true, expensive: false, interfaceChanged: false)
        h.control.enteredBackground()
        h.control.kick(.opened)
        await clock.advance(by: 300)
        XCTAssertEqual(h.sockets.count, 2, "in the background")
    }

    func testThePolicyLetsItPastTheFloorAlone() {
        func kick(connecting: Bool = false, dormant: Bool = false, stopped: Bool = false, held: Bool = false,
                  suspended: Bool = false, path: Bool = true, attempts: Int = 2, opened: Int = 2) -> ReconnectPolicy.Kick {
            policy.kick(.opened, connecting: connecting, dormant: dormant, stopped: stopped, held: held, selected: true,
                        suspended: suspended, pathSatisfied: path, attempts: attempts, sinceLastAttempt: 11, opened: opened)
        }
        XCTAssertEqual(kick(), .budgeted)
        for no in [kick(connecting: true), kick(dormant: true), kick(stopped: true), kick(held: true), kick(suspended: true), kick(path: false),
                   kick(attempts: 1), kick(opened: 3)] {
            XCTAssertEqual(no, .ignore)
        }
        XCTAssertEqual(policy.untilRoom(sinceAttempts: []), 0)
        XCTAssertEqual(policy.untilRoom(sinceAttempts: [5]), 0)
        XCTAssertEqual(policy.untilRoom(sinceAttempts: [30, 20]), 70)
        XCTAssertEqual(policy.untilRoom(sinceAttempts: [500, 30, 20]), 70)
        XCTAssertEqual(policy.untilRoom(sinceAttempts: [100, 1]), 0)
    }
}
