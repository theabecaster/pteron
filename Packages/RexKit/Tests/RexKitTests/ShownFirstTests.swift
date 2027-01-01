import XCTest
@testable import RexKit

/// After a lost connection the panes on screen come back first: of the live panes off screen none opens a socket before
/// those are current, or ten seconds have passed, and then on a slow link one after another (`SnapshotTurns`).
@MainActor
final class ShownFirstTests: XCTestCase {
    typealias PathLink = DownHostSocketCountTests.PathLink

    /// The steps of the hold, ended by the test.
    @MainActor
    private final class Steps {
        private var sleepers: [CheckedContinuation<Void, Never>] = []
        var waits: Bool { !sleepers.isEmpty }
        func sleep() async { await withCheckedContinuation { sleepers.append($0) } }
        func end() {
            let all = sleepers
            sleepers = []
            for s in all { s.resume() }
        }
    }

    @MainActor
    private struct Pane {
        let link: PathLink
        let stream: TerminalStream
        let sink = StreamFenceTests.Sink()
        let log = SleepLog()
        /// The sockets since the loss.
        var dialled: Int { link.opened - 1 }
    }

    private var clock: FakeControlClock!
    private var sockets: FakeControlSockets!
    private var control: RexControl!
    private var steps: Steps!
    private var shown: Pane!
    private var unseen: [Pane] = []

    override func setUp() async throws {
        clock = FakeControlClock()
        clock.yields = 40
        sockets = FakeControlSockets()
        control = RexControl(address: "https://desk.example.ts.net", client: ClientInfo(name: "test", version: "0", label: "test"),
                             clock: clock, transport: sockets, random: { 0.5 })
        let control = control!, steps = Steps()
        self.steps = steps
        control.snapshotTurns.holdSleep = { _ in await steps.sleep() }
        Task { @MainActor in try? await control.connect() }
        await pump()
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
        shown = await live("block:shown")
        unseen = []
        for n in 0..<5 {
            let pane = await live("block:\(n)")
            pane.stream.isOnScreen = false
            unseen.append(pane)
        }
    }

    override func tearDown() async throws {
        for p in unseen + [shown] { p!.stream.stop() }
        control.disconnect()
        steps.end()
        await pump()
        (control, shown, unseen) = (nil, nil, [])
    }

    private func wait(_ what: String, line: UInt = #line, _ condition: @MainActor () -> Bool) async {
        let came = await eventually(condition)
        XCTAssertTrue(came, what, line: line)
    }

    private func live(_ block: String) async -> Pane {
        let link = PathLink(control)
        let pane = Pane(link: link, stream: TerminalStream(control: control, link: link, sessionID: "session:1", blockID: block))
        pane.stream.sink = pane.sink
        // What four live streams and more give a checked socket: it has to pass for real too.
        for n in 2...3 { pane.log.real.insert(longSilence * n) }
        pane.log.attach(to: pane.stream)
        pane.stream.start()
        await wait("its HELLO") { link.sockets.first?.isHello == true }
        link.sockets[0].push(Wire.opening)
        await wait("the pane to be current") { pane.stream.isCurrent }
        return pane
    }

    private var dialled: [Int] { unseen.map(\.dialled) }

    /// Everything is lost, and the control connection is back. The shown pane's RESUME gets no answer yet.
    private func loseAll(slow: Bool = true) async {
        let trip = slow ? 0.4 : 0.03
        control.tripForTesting = trip
        shown.link.plan = .silent
        for p in unseen { p.link.plan = .silent }
        sockets.last.failReceive()
        for p in unseen + [shown] { p!.link.sockets[0].drop() }
        await settle()
        await clock.advance(by: 1)
        sockets.last.welcome()
        control.measureForTesting(trip)
        await wait("the shown pane's RESUME") { self.shown.dialled == 1 }
        await settle()
        XCTAssertTrue(shown.link.sockets[1].isResume)
    }

    /// The person opens a tab while one of those off screen has its turn: the next one waits for that tab too.
    func testAPaneOpenedBetweenTwoTurnsHoldsTheNext() async {
        await loseAll()
        answer(shown)
        await wait("the shown pane to be current") { self.shown.stream.isCurrent }
        steps.end()
        await wait("the first") { self.dialled == [1, 0, 0, 0, 0] }
        unseen[4].stream.isOnScreen = true
        await wait("the opened one") { self.dialled == [1, 0, 0, 0, 1] }
        answer(unseen[0])
        await settle()
        XCTAssertEqual(dialled, [1, 0, 0, 0, 1])
        answer(unseen[4])
        await wait("it to be current") { self.unseen[4].stream.isCurrent }
        steps.end()
        await wait("the next") { self.dialled == [1, 1, 0, 0, 1] }
    }

    private func answer(_ pane: Pane) { pane.link.sockets[1].push(FakeLink.welcome(keepMs: 7_200_000)) }

    func testOnlyTheShownPaneDialsUntilItIsCurrentAndThenTheOthersOneAfterAnother() async {
        await loseAll()
        XCTAssertTrue(control.linkIsSlow)
        for _ in 0..<5 {
            await wait("a step of the hold") { self.steps.waits }
            steps.end()
            await settle()
        }
        XCTAssertEqual(dialled, [0, 0, 0, 0, 0], "beside the one the person waits for")
        answer(shown)
        await wait("the shown pane to be current") { self.shown.stream.isCurrent }
        steps.end()
        for n in 1...5 {
            await wait("number \(n)") { self.dialled.reduce(0, +) == n }
            await settle()
            XCTAssertEqual(dialled.reduce(0, +), n, "one at a time")
            let next = unseen.first { $0.dialled == 1 && $0.stream.isLive == false }
            XCTAssertEqual(next?.link.sockets[1].isResume, true)
            if let next { answer(next) }
        }
        await wait("all of them to run") { self.unseen.allSatisfy(\.stream.isLive) }
    }

    /// A tab that is opened a moment after a hiccup of a good link finds its pane running.
    func testOnAGoodLinkTheOthersGoTogetherOnceTheShownPaneIsCurrent() async {
        await loseAll(slow: false)
        XCTAssertFalse(control.linkIsSlow)
        XCTAssertEqual(dialled, [0, 0, 0, 0, 0])
        answer(shown)
        await wait("the shown pane to be current") { self.shown.stream.isCurrent }
        steps.end()
        await wait("all five, none of them answered") { self.dialled == [1, 1, 1, 1, 1] }
        XCTAssertFalse(control.snapshotTurns.isHeld)
    }

    func testAShownPaneThatNeverComesBackHoldsThemForTenSeconds() async {
        await loseAll()
        let all = Int((SnapshotTurns.longestHold / SnapshotTurns.holdStep).rounded())
        for step in 1...all {
            await wait("step \(step)") { self.steps.waits }
            if step == all { XCTAssertEqual(dialled, [0, 0, 0, 0, 0]) }
            steps.end()
            await Task.yield()
        }
        XCTAssertFalse(shown.stream.isCurrent)
        for n in 1...5 {
            await wait("number \(n)") { self.dialled.reduce(0, +) == n }
            if let next = unseen.first(where: { $0.dialled == 1 && !$0.stream.isLive }) { answer(next) }
        }
    }

    /// The person opens one of those that wait.
    func testOneThatComesOnScreenInTheHoldGoesAtOnce() async {
        await loseAll()
        XCTAssertEqual(dialled, [0, 0, 0, 0, 0])
        unseen[3].stream.isOnScreen = true
        await wait("its RESUME") { self.dialled == [0, 0, 0, 1, 0] }
    }
}
