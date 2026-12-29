import XCTest
@testable import RexKit

/// The link the weak-link scenarios run on does what it says.
@MainActor
final class WeakLinkModelTests: XCTestCase {
    private let clock = FakeControlClock()

    override func setUp() async throws { clock.yields = 5 }

    private func link(_ shape: LinkShape) -> WeakLink { WeakLink(clock: clock, shape: shape) }

    /// The times at which messages of these sizes, sent now on one flow, arrive.
    private func arrivals(_ sizes: [Int], on lane: WeakFlow.Lane, of link: WeakLink, within: Double = 60) async -> [Double] {
        var times: [Double] = []
        for n in sizes { lane.send(n) { times.append(link.time) } }
        await clock.advance(by: within)
        return times
    }

    func testAMessageTakesItsBytesAndOneWay() async {
        let link = link(.weak)
        let times = await arrivals([8192, 65_536], on: WeakFlow(link).down, of: link)
        XCTAssertEqual(times.count, 2)
        XCTAssertEqual(times[0], 1.7, accuracy: 0.001)
        XCTAssertEqual(times[1], 9.7, accuracy: 0.001, "behind the first on the same connection")
    }

    func testConnectionsShareTheRateAndDoNotWaitForEachOther() async {
        let link = link(.weak)
        let big = WeakFlow(link), small = WeakFlow(link)
        var bigAt = 0.0, smallAt = 0.0
        big.down.send(65_536) { bigAt = link.time }
        small.down.send(1200) { smallAt = link.time }
        await clock.advance(by: 30)
        XCTAssertEqual(smallAt, 0.7 + 2 * 1200 / 8192, accuracy: 0.001, "its turn comes after one segment")
        XCTAssertEqual(bigAt, 0.7 + (65_536 + 1200) / 8192, accuracy: 0.001)
    }

    func testTheTwoWaysDoNotShareTheRate() async {
        let link = link(.weak)
        let flow = WeakFlow(link)
        flow.down.send(65_536) {}
        let times = await arrivals([1200], on: flow.up, of: link)
        XCTAssertEqual(times[0], 0.7 + 1200 / 8192, accuracy: 0.001)
    }

    /// Ten segments, the second one lost: the first arrives as ever, and everything behind the
    /// second waits until it came again, a round trip after the third segment behind it left.
    func testALostSegmentHoldsBackWhatIsBehindItOnItsConnectionOnly() async {
        let link = link(.weak)
        let flow = WeakFlow(link), other = WeakFlow(link)
        flow.down.loses = [1]
        var otherAt = 0.0
        let segment = 1200.0 / 8192
        clock.after(5 * segment) { other.down.send(1200) { otherAt = link.time } }
        let times = await arrivals([Int](repeating: 1200, count: 10), on: flow.down, of: link)
        XCTAssertEqual(times[0], 0.7 + segment, accuracy: 0.001)
        let again = 5 * segment + 1.4 + segment + 0.7
        XCTAssertEqual(times[1], again, accuracy: segment)
        XCTAssertEqual(times[9], times[1], "all of it at once")
        XCTAssertLessThan(otherAt, times[1] - 1)
    }

    func testALostSegmentWithNothingBehindItWaitsForTheLongTimer() async {
        let link = link(.weak)
        let flow = WeakFlow(link)
        flow.down.loses = [0]
        let times = await arrivals([1200], on: flow.down, of: link)
        XCTAssertEqual(times[0], 2 * 1200 / 8192 + 2.8 + 0.7, accuracy: 0.001)
    }

    func testRandomLossIsTheSameEveryTimeAndLosesNoMessage() async {
        var runs: [[Double]] = []
        for _ in 0..<2 {
            let link = link(.weak.losing(0.08))
            let start = link.time
            runs.append(await arrivals([Int](repeating: 4096, count: 40), on: WeakFlow(link).down, of: link, within: 200).map { $0 - start })
        }
        XCTAssertEqual(runs[0].count, 40)
        XCTAssertGreaterThan(runs[0][39], 21, "slower than without loss")
        for (a, b) in zip(runs[0], runs[1]) { XCTAssertEqual(a, b, accuracy: 0.001) }
    }

    func testAnOutageIsSilent() async {
        let link = link(.weak)
        let flow = WeakFlow(link)
        clock.after(2) { link.isOut = true }
        let times = await arrivals([1200, 65_536], on: flow.down, of: link)
        XCTAssertEqual(times.count, 1)
    }

    // MARK: The two transports

    /// A pane's flood of 128 KiB and then a ping on the control socket: only a shared connection
    /// makes the pong wait for the flood. The pane's own pong waits for it on both.
    func testAFloodDelaysTheControlPongOnlyOnASharedConnection() async throws {
        for (kind, late) in [(WeakTransport.Kind.sockets, false), (.channels, true)] {
            let rig = WeakRig(kind, .weak)
            await rig.start(history: 0)
            rig.server.write(128 * 1024, in: "block:1")
            var control: Double?, pane: Double?
            let from = rig.time
            rig.transport.controls[0].ping { _ in control = rig.time - from }
            rig.transport.panes[0].ping { _ in pane = rig.time - from }
            await rig.clock.advance(by: 30)
            XCTAssertEqual(try XCTUnwrap(control), late ? 16.7 : 1.55, accuracy: 0.3, "\(kind)")
            XCTAssertEqual(try XCTUnwrap(pane), 16.7, accuracy: 0.3, "\(kind)")
            await rig.stop()
        }
    }

    /// 600 KB for a pane whose messages nobody takes: over a channel, no more than the window and
    /// what is read ahead comes, and the control socket still gets its pong.
    func testAPaneThatIsNotReadStopsAtItsWindow() async {
        let rig = WeakRig(.channels, .good)
        await rig.start(history: 0)
        rig.pane.stream.pauseReading()
        let before = rig.transport.heard
        rig.server.write(1_000_000, in: "block:1")
        await rig.clock.advance(by: 20)
        XCTAssertEqual(Double(rig.transport.heard - before), Double(2 * WeakSocket.window), accuracy: 70_000)
        rig.pane.stream.resumeReading()
        await rig.clock.advance(by: 20)
        XCTAssertGreaterThanOrEqual(rig.transport.heard - before, 1_000_000)
        await rig.stop()
    }

    /// Rex ends a client whose control socket closed, and keeps one whose connection was lost: the
    /// table in the plan's first section.
    func testHowTheControlSocketEndsDecidesWhatThePaneGets() async {
        for kind in [WeakTransport.Kind.sockets, .channels] {
            // With the short deadlines no SSH connection is made on this link at all.
            let rig = WeakRig(kind, .weak, expensive: true)
            await rig.start(history: 1000)
            rig.transport.controls[0].end(kind == .sockets ? .frame(nil) : .lost)
            rig.transport.panes[0].abort()
            await rig.clock.advance(by: 60)
            XCTAssertEqual(rig.server.welcomes.map(\.resumed), [false, kind == .channels], "\(kind)")
            XCTAssertEqual(rig.server.snapshots, kind == .channels ? 1 : 2, "\(kind)")
            XCTAssertEqual(rig.server.resumes, kind == .channels ? 1 : 0, "\(kind)")
            await rig.stop()
        }
    }
}
