import XCTest
@testable import RexKit

/// What the server still had to say when the stream came back must be on the screen before the
/// catch-up fence comes down, however long it takes: a message of 11 KB takes 113 ms at 780 kbit/s,
/// far past the fence's quiet of 40 ms.
@MainActor
final class WeakFenceTests: XCTestCase {
    /// One compressed message of 64 KB of plain output.
    private static let message = 11_000
    private static let kinds = [WeakTransport.Kind.sockets, .channels]

    /// A pane whose program wrote `missed` bytes while it was parked comes back, and Return is typed at
    /// its old screen in that moment. Returns the time it came back.
    private func comeBack(_ rig: WeakRig, missed: Int) async -> Double {
        rig.pane.stream.park()
        await rig.clock.advance(by: 1)
        if missed > 0 { rig.server.write(missed, in: "block:1") }
        let t0 = rig.time
        rig.pane.stream.unpark()
        rig.pane.stream.send(text: "\r")
        return t0
    }

    private func writes(_ rig: WeakRig) -> [Double] {
        rig.server.calls.filter { $0.method == "com.superlogical.terminal.write" }.map(\.at)
    }

    func testTheFenceWaitsForAReplayThatTakesLongerThanItsQuiet() async {
        for kind in Self.kinds {
            let rig = WeakRig(kind, .threeG)
            await rig.start(history: 1000)
            _ = await comeBack(rig, missed: Self.message)
            await rig.until(10, step: 0.01) { !rig.pane.stream.isFenced }
            XCTAssertFalse(rig.pane.stream.isFenced, "\(kind)")
            XCTAssertEqual(rig.pane.fed, Self.message, "\(kind): the fence came down over the old screen")
            await rig.clock.advance(by: 5)
            XCTAssertEqual(writes(rig), [], "\(kind): Return was typed at another screen")
            await rig.stop()
        }
    }

    /// The program writes while its snapshot is on the way: that comes right behind the snapshot's end.
    func testTheFenceWaitsForOutputBehindTheSnapshotsEnd() async {
        for kind in Self.kinds {
            let rig = WeakRig(kind, .threeG)
            await rig.start(history: 1000)
            rig.server.messageBytes = WeakRexServer.mostInAMessage
            rig.server.snapshotBytes = 150_000
            let ends = rig.pane.snapshotEnds.count
            rig.pane.stream.restart()
            await rig.until(10, step: 0.01) { rig.server.snapshots == 2 }
            await rig.clock.advance(by: 0.5)
            rig.server.write(Self.message, in: "block:1")
            await rig.until(20, step: 0.01) { !rig.pane.stream.isFenced }
            XCTAssertEqual(rig.pane.snapshotEnds.count, ends + 1, "\(kind)")
            XCTAssertEqual(rig.pane.fed, Self.message, "\(kind): the fence came down before what followed the snapshot")
            await rig.stop()
        }
    }

    /// The first pong is behind 90 KB, and says nothing of what the program wrote meanwhile.
    func testAPongBehindALongReplayIsAskedForAgain() async {
        for kind in Self.kinds {
            let rig = WeakRig(kind, .threeG)
            await rig.start(history: 1000)
            rig.server.messageBytes = WeakRexServer.mostInAMessage
            let resumes = rig.server.resumes
            _ = await comeBack(rig, missed: 90_000)
            await rig.until(10, step: 0.01) { rig.server.resumes == resumes + 1 }
            await rig.clock.advance(by: 0.4)
            rig.server.write(Self.message, in: "block:1")
            await rig.until(20, step: 0.01) { !rig.pane.stream.isFenced }
            XCTAssertEqual(rig.pane.fed, 90_000 + Self.message, "\(kind)")
            XCTAssertEqual(rig.sockets(of: rig.pane).last?.pings.count, 2, "\(kind)")
            await rig.stop()
        }
    }

    /// Behind a megabyte of output the pong takes ten seconds. Ctrl-C can't wait for that.
    func testAPaneThatNeverPausesTakesInputBeforeItsPong() async throws {
        let rig = WeakRig(.sockets, .threeG)
        await rig.start(history: 1000)
        let t0 = await comeBack(rig, missed: 1_000_000)
        await rig.until(20, step: 0.01) { !rig.pane.stream.isFenced }
        let down = try XCTUnwrap(rig.pane.fence.last)
        XCTAssertFalse(down.up)
        XCTAssertLessThan(down.at - t0, 2.5)
        let ping = try XCTUnwrap(rig.sockets(of: rig.pane).last?.pings.first)
        XCTAssertNil(ping.pong)
        rig.pane.stream.send(text: "\u{3}")
        await rig.clock.advance(by: 1)
        XCTAssertEqual(writes(rig).count, 1, "Ctrl-C, and not the Return")
        await rig.stop()
    }

    /// Nothing was missed: the Return goes, once, though its second is over by then on this link. In
    /// the same house the wait is one short round trip more than the fence's quiet.
    func testAnIdlePaneTakesTheHeldReturn() async throws {
        for (shape, most) in [(LinkShape.threeG, 0.2 + 0.041), (.near, 0.040 + 0.006)] {
            let rig = WeakRig(.sockets, shape)
            await rig.start(history: 1000)
            let t0 = await comeBack(rig, missed: 0)
            await rig.clock.advance(by: 5)
            let down = try XCTUnwrap(rig.pane.fence.last), asked = try XCTUnwrap(rig.sockets(of: rig.pane).last?.pings.first?.sent)
            XCTAssertFalse(down.up)
            // The ping leaves as the WELCOME comes.
            XCTAssertLessThanOrEqual(down.at - asked, most)
            if shape.oneWay == LinkShape.threeG.oneWay { XCTAssertGreaterThan(down.at - t0, 1) }
            XCTAssertEqual(writes(rig).count, 1)
            await rig.stop()
        }
    }

    /// The socket answers the RESUME and then nothing more: it is given up, and the next one lowers the fence.
    func testASocketThatDiesBehindItsWelcomeIsReplaced() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.start(history: 1000)
        let resumes = rig.server.resumes
        _ = await comeBack(rig, missed: 0)
        await rig.until(10, step: 0.01) { rig.server.resumes == resumes + 1 && rig.sockets(of: rig.pane).last?.pings.isEmpty == false }
        let first = rig.sockets(of: rig.pane).last
        first?.flow.down.isStuck = true
        await rig.until(60) { !rig.pane.stream.isFenced }
        XCTAssertFalse(rig.pane.stream.isFenced)
        XCTAssertEqual(first?.isOver, true)
        XCTAssertEqual(rig.server.resumes, resumes + 2)
        XCTAssertEqual(writes(rig), [], "the Return was typed too long ago")
        await rig.stop()
    }

    // MARK: A control connection that was lost and goes on

    /// Over HTTPS the data socket has a connection of its own. It is stalled as well, and what the
    /// program wrote meanwhile is stuck in it.
    func testAReturnTypedOfflineWaitsForAStalledDataSocket() async {
        let rig = WeakRig(.sockets, .good)
        await rig.start(history: 1000)
        rig.sockets(of: rig.pane)[0].flow.down.isStuck = true
        rig.server.write(500, in: "block:1")
        rig.transport.controls[0].push(close: 1001)
        await rig.until(5, step: 0.01) { rig.control.state != .connected }
        rig.pane.stream.send(text: "\r")
        await rig.until(30, step: 0.01) { rig.control.state == .connected }
        XCTAssertEqual(rig.server.welcomes.last?.resumed, true)
        await rig.until(60) { rig.pane.fed == 500 && !rig.pane.stream.isFenced }
        XCTAssertEqual(rig.pane.fed, 500)
        await rig.clock.advance(by: 5)
        XCTAssertEqual(writes(rig), [])
        await rig.stop()
    }
}
