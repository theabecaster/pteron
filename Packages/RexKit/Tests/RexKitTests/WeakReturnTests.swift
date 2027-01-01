import XCTest
@testable import RexKit

/// A return to the front on a weak link, to a pane whose program wrote meanwhile. The same on a good
/// link is in `WeakLinkTests`.
@MainActor
final class WeakReturnTests: XCTestCase {
    /// The pane's own pong is behind 64 KiB of its output, far past both of a return's waits. The
    /// socket is kept, and the fence stays up until that pong.
    func testAPaneCatchingUpAtAReturnKeepsItsSocketAndItsFence() async throws {
        for c in WeakScenarios.sockets + WeakScenarios.channels {
            let f = await WeakScenarios.comeBack(c) { $0.server.write(64 * 1024, in: "block:1") }
            XCTAssertEqual(f.drops, [], "\(c)")
            XCTAssertEqual(f.resumes, 0, "\(c)")
            let pane = f.panes[0]
            XCTAssertEqual(pane.sockets, 1, "\(c)")
            // The first pong is seconds old when it comes: the program may have written since.
            XCTAssertEqual(pane.pings.count, 2, "\(c)")
            let pong = try XCTUnwrap(pane.pings.first?.pong, "\(c)")
            XCTAssertGreaterThan(pong, 5, "\(c): the pong has to be late")
            XCTAssertEqual(pane.fence.map(\.up), [true, false], "\(c)")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(pane.fence.last).at, try XCTUnwrap(pane.pings.last?.pong), "\(c)")
        }
    }

    /// Between two of its messages a snapshot is silent for far longer than a return's waits.
    func testAReturnInTheMiddleOfASnapshotKeepsItsSocket() async throws {
        for c in WeakScenarios.sockets + WeakScenarios.channels {
            let f = await WeakScenarios.comeBackInASnapshot(c)
            XCTAssertEqual(f.drops, [], "\(c)")
            XCTAssertEqual(f.resumes, 0, "\(c)")
            XCTAssertEqual(f.snapshots, 0, "\(c)")
            let pane = f.panes[0]
            XCTAssertEqual(pane.snapshotEnds.count, 1, "\(c)")
            let pong = try XCTUnwrap(pane.pings.first?.pong, "\(c)")
            XCTAssertEqual(pane.fence.map(\.up), [false], "\(c)")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(pane.fence.last).at, pong, "\(c)")
        }
    }

    /// A tab is left for another while its history comes anew over its old screen, and opened again at once. What was
    /// typed as it was left is said to be dropped, and the rest is as if it had never been away.
    func testATabThatIsLeftInTheMiddleOfItsLoadComesBackWhole() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.measured()
        rig.server.snapshotBytes = 100_000
        let pane = rig.pane, s = pane.stream, ends = pane.snapshotEnds.count
        pane.drawsTheSame = true
        s.restart()
        await rig.until(20) { pane.snapshotsBegun == 2 }
        s.send(text: "lost")
        s.park()
        XCTAssertEqual(pane.notices, [.stillReconnecting])
        let other = rig.open("block:2")
        await rig.clock.advance(by: 0.3)
        other.stream.park()
        s.unpark()
        s.send(text: "k")
        await rig.until(30) { s.isCurrent }
        XCTAssertTrue(s.isCurrent)
        XCTAssertFalse(s.loadsHistory)
        await rig.clock.advance(by: 1)
        XCTAssertEqual(pane.snapshotEnds.count, ends + 1, "the history is whole, once")
        XCTAssertEqual(rig.server.typed.map(\.text), ["k"])
        XCTAssertEqual(pane.notices, [.stillReconnecting])
        XCTAssertEqual(rig.server.refusals, [], "no RESUME that is sure to be refused")
        await rig.stop()
    }

    /// The end of a short snapshot is the arrival on a whole connection too: no pane's socket is asked.
    func testAFirstVisitToAShortTabAsksNothing() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.measured()
        let other = rig.open("block:2")
        await rig.until(20) { other.stream.isCurrent }
        XCTAssertTrue(other.stream.isCurrent)
        XCTAssertEqual(rig.sockets(of: other).map(\.pings.count), [0])
        await rig.stop()
    }

    /// Nothing more comes on the control socket, nor for the second pane, while the first one is busy.
    /// Its bytes keep the control connection past the deadline; from there on each pane answers for
    /// itself.
    func testABusyPaneDoesNotVouchForAStuckOne() async throws {
        let rig = WeakRig(.sockets, .weak)
        await rig.start(history: 1000, panes: 2)
        let f = await WeakScenarios.facts(of: rig) {
            rig.transport.controls[0].flow.down.isStuck = true
            rig.sockets(of: rig.panes[1])[0].flow.down.isStuck = true
            for i in 0..<60 { rig.clock.after(Double(i) / 2) { rig.server.write(600, in: "block:1") } }
            rig.control.checkLiveness()
            await rig.clock.advance(by: 15)
        }
        XCTAssertEqual(f.drops, [], "the control connection waits on")
        let deadline = rig.policy.pongDeadline
        for pane in f.panes {
            XCTAssertEqual(try XCTUnwrap(pane.fence.first).at, deadline, accuracy: 0.1)
        }
        XCTAssertEqual(f.panes[0].pings.count, 3, "it writes all the while, and each pong takes a round trip of 1.4 s")
        XCTAssertEqual(f.panes[1].pings.count, 1)
        XCTAssertEqual(f.panes[0].sockets, 1)
        XCTAssertEqual(f.panes[0].fence.map(\.up), [true, false])
        XCTAssertTrue(rig.sockets(of: rig.panes[1])[0].isOver, "it stayed silent")
        await rig.stop()
    }

    /// On a good link a large reply holds the control pong back for seconds, inside its deadline:
    /// no pane is asked and none is fenced.
    func testALargeReplyOnAGoodLinkFencesNoPane() async throws {
        for kind in [WeakTransport.Kind.sockets, .channels] {
            let rig = WeakRig(kind, .good)
            await rig.start(history: 1000)
            rig.server.replyBytes["block_creator.list"] = 8 * 1024 * 1024
            let f = await WeakScenarios.facts(of: rig) {
                Task { _ = try? await rig.control.call("block_creator.list") }
                for _ in 0..<20 { await Task.yield() }
                rig.control.checkLiveness()
                await rig.clock.advance(by: 40)
            }
            let pong = try XCTUnwrap(f.firstPong, "\(kind)")
            XCTAssertGreaterThan(pong, 3, "\(kind): it came behind the reply")
            XCTAssertLessThan(pong, rig.policy.pongDeadline, "\(kind)")
            XCTAssertEqual(f.drops, [], "\(kind)")
            XCTAssertTrue(f.panes[0].fence.isEmpty, "\(kind)")
            XCTAssertTrue(f.panes[0].pings.isEmpty, "\(kind)")
            await rig.stop()
        }
    }
}
