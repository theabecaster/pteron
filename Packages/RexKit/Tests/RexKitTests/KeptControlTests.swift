import XCTest
@testable import RexKit

/// A control socket that got no answer is kept until another one has its welcome: URLSession's `cancel()`
/// sends a close frame, which ends the client and every stream when it arrives.
@MainActor
final class KeptControlTests: XCTestCase {
    /// At rest, then the link is gone and the connection is asked. Returns once it was given up.
    private func lost(_ kind: WeakTransport.Kind = .sockets, _ before: (WeakRig) -> Void = { _ in }) async -> WeakRig {
        let rig = WeakRig(kind, .threeG)
        await rig.start(history: 20_000)
        before(rig)
        rig.link.isOut = true
        rig.control.checkLiveness()
        await rig.until(60) { rig.drops.count == 1 }
        return rig
    }

    func testAGapLeavesTheClientAndThePanesHistory() async {
        let rig = await lost()
        rig.link.isOut = false
        await rig.until(60) { rig.control.state == .connected && rig.pane.stream.isCurrent }
        XCTAssertEqual(rig.server.welcomes.last?.resumed, true)
        XCTAssertEqual(rig.server.snapshots, 1, "no history again")
        XCTAssertEqual(rig.server.resumes, 1)
        XCTAssertTrue(rig.transport.controls[0].isOver, "ended by the welcome")
        await rig.clock.advance(by: 30)
        XCTAssertEqual(rig.control.state, .connected)
        XCTAssertEqual(rig.server.snapshots, 1)
        await rig.stop()
    }

    func testItEndsWithWhateverEndsTheWaitForAWelcome() async {
        let ways: [(String, (WeakRig) -> Void)] = [
            ("disconnect", { $0.control.disconnect() }), ("background", { $0.control.enteredBackground() }),
        ]
        for (name, end) in ways {
            let rig = await lost()
            XCTAssertFalse(rig.transport.controls[0].isOver, name)
            end(rig)
            XCTAssertTrue(rig.transport.controls[0].isOver, name)
            await rig.stop()
        }
    }

    /// A computer that is off gets nothing for longer than the server would keep the client.
    func testItEndsAfterAMinute() async {
        let rig = await lost()
        await rig.clock.advance(by: 59)
        XCTAssertFalse(rig.transport.controls[0].isOver)
        await rig.clock.advance(by: 2)
        XCTAssertTrue(rig.transport.controls[0].isOver)
        XCTAssertLessThanOrEqual(rig.transport.controls.filter { !$0.isOver }.count, 1, "the attempt's own")
        await rig.stop()
    }

    /// Over SSH the next control socket is a link of its own, and nothing is sent at the end of the old one.
    func testOverSSHNothingIsKept() async {
        let rig = await lost(.channels)
        XCTAssertTrue(rig.transport.controls[0].isOver)
        await rig.stop()
    }

    /// Nobody goes on with its client: a connection for one short job, and a client that was refused its set-up.
    func testNothingIsKeptForAClientThatNobodyGoesOnWith() async {
        let ways: [(String, (WeakRig) -> Void)] = [
            ("one-shot", { $0.control.triesOnce = true }),
            ("refused", { $0.control.refusal = RexError(code: "forbidden", message: "", status: 403) }),
        ]
        for (name, before) in ways {
            let rig = await lost(.sockets, before)
            XCTAssertTrue(rig.transport.controls[0].isOver, name)
            await rig.stop()
        }
    }

    func testItEndsWhenNothingIsTriedAnyMore() async {
        let rig = await lost()
        XCTAssertFalse(rig.transport.controls[0].isOver)
        rig.server.admitsNobody = true
        rig.link.isOut = false
        await rig.until(40) { rig.control.retryStopped }
        XCTAssertTrue(rig.control.retryStopped)
        XCTAssertTrue(rig.transport.controls[0].isOver)
        await rig.stop()
    }
}
