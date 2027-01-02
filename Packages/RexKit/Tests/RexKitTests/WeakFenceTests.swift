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

    /// The control connection is lost and comes back with the same client. The data sockets stay.
    private func reconnect(_ rig: WeakRig, offline: () async -> Void = {}) async {
        rig.transport.controls.last?.push(close: 1001)
        await rig.until(5, step: 0.01) { rig.control.state != .connected }
        await offline()
        await rig.until(60, step: 0.001) { rig.control.state == .connected }
        XCTAssertEqual(rig.server.welcomes.last?.resumed, true)
    }

    /// The phone moved from the good link, on which the rig began, to the one under test.
    private func changeRoute(_ rig: WeakRig) {
        rig.control.pathChanged(satisfied: true, expensive: rig.control.onExpensivePath, interfaceChanged: true)
    }

    private func typed(_ rig: WeakRig) -> [String] { rig.server.typed.map(\.text) }

    // MARK: What is still on its way

    func testTheFenceWaitsForAReplayThatTakesLongerThanItsQuiet() async {
        for kind in Self.kinds {
            let rig = WeakRig(kind, .threeG)
            await rig.start(history: 1000)
            _ = await comeBack(rig, missed: Self.message)
            await rig.until(10, step: 0.01) { !rig.pane.stream.isFenced }
            XCTAssertFalse(rig.pane.stream.isFenced, "\(kind)")
            XCTAssertEqual(rig.pane.fed, Self.message, "\(kind): the fence came down over the old screen")
            await rig.clock.advance(by: 5)
            XCTAssertEqual(typed(rig), [], "\(kind): Return was typed at another screen")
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

    /// A return in the middle of a snapshot pings behind it. The program's question comes behind that pong.
    func testAReturnsPingFromBeforeTheSnapshotsEndDoesNotLowerTheFence() async {
        for kind in Self.kinds {
            let rig = WeakRig(kind, .threeG)
            await rig.start(history: 0)
            rig.server.messageBytes = WeakRexServer.mostInAMessage
            rig.server.snapshotBytes = 100_000
            let begun = rig.pane.snapshotsBegun
            rig.pane.stream.restart()
            await rig.until(10, step: 0.01) { rig.pane.snapshotsBegun == begun + 1 }
            rig.pane.stream.wake()
            await rig.clock.advance(by: 0.3)
            rig.server.write(Self.message, in: "block:1")
            await rig.until(20, step: 0.01) { !rig.pane.stream.isFenced }
            XCTAssertEqual(rig.pane.fed, Self.message, "\(kind)")
            await rig.stop()
        }
    }

    /// A pong that was behind output for longer than 300 ms says nothing of what the program wrote
    /// meanwhile, however many bytes that output has. The question comes behind the first pong, and
    /// behind the second one.
    func testAPongThatIsOldIsAskedForAgain() async {
        for kind in Self.kinds {
            for (missed, pings) in [(20_000, 1), (40_000, 2), (WeakRexServer.mostInAMessage, 2), (90_000, 2)] {
                let rig = WeakRig(kind, .threeG)
                await rig.start(history: 1000)
                rig.server.messageBytes = WeakRexServer.mostInAMessage
                let resumes = rig.server.resumes
                _ = await comeBack(rig, missed: missed)
                await rig.until(10, step: 0.01) { rig.server.resumes == resumes + 1 }
                // It writes while the replay is on its way, where that takes long enough.
                await rig.clock.advance(by: 0.2)
                let more = pings > 1 ? Self.message : 0
                if more > 0 { rig.server.write(more, in: "block:1") }
                await rig.until(20, step: 0.01) { !rig.pane.stream.isFenced }
                XCTAssertEqual(rig.pane.fed, missed + more, "\(kind), \(missed)")
                XCTAssertEqual(rig.sockets(of: rig.pane).last?.pings.count, pings, "\(kind), \(missed)")
                XCTAssertEqual(typed(rig), [])
                await rig.stop()
            }
        }
    }

    /// The same on a socket whose own round trip is known from this link: 35 KB hold the pong back for
    /// about 260 ms more than that.
    func testAPongIsOldByTheLinksOwnRoundTrip() async {
        for kind in Self.kinds {
            let rig = WeakRig(kind, .threeG)
            await rig.start(history: 1000)
            changeRoute(rig)
            rig.server.messageBytes = WeakRexServer.mostInAMessage
            rig.pane.stream.wake()
            await rig.until(10, step: 0.01) { !rig.pane.stream.isFenced }
            let asked = rig.sockets(of: rig.pane).last?.pings.count ?? 0
            rig.server.write(35_000, in: "block:1")
            rig.pane.stream.wake()
            await rig.clock.advance(by: 0.25)
            rig.server.write(Self.message, in: "block:1")
            await rig.until(20, step: 0.01) { !rig.pane.stream.isFenced }
            XCTAssertEqual(rig.pane.fed, 35_000 + Self.message, "\(kind)")
            XCTAssertEqual(rig.sockets(of: rig.pane).last?.pings.count, asked + 2, "\(kind)")
            await rig.stop()
        }
    }

    func testOutputBehindTheSecondPongIsWaitedForToo() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.start(history: 1000)
        rig.server.messageBytes = WeakRexServer.mostInAMessage
        _ = await comeBack(rig, missed: 90_000)
        await rig.until(10, step: 0.01) { rig.server.resumes == 1 }
        await rig.clock.advance(by: 0.4)
        rig.server.write(40_000, in: "block:1")
        await rig.until(10, step: 0.01) { rig.sockets(of: rig.pane).last?.pings.count == 2 }
        // The second ping is at the server, its pong behind what is left of those.
        await rig.clock.advance(by: 0.15)
        rig.server.write(Self.message, in: "block:1")
        await rig.until(20, step: 0.01) { !rig.pane.stream.isFenced }
        XCTAssertEqual(rig.pane.fed, 90_000 + 40_000 + Self.message)
        await rig.stop()
    }

    /// The answer to a ping can pass the replay when the ping is faster than the server begins it. The
    /// quiet still covers a replay that comes within it. One that comes later than that is not covered:
    /// no server says when a replay begins.
    func testAPongAheadOfTheReplayLeavesTheQuietAsTheGuard() async {
        for (delay, covered) in [(0.001, true), (0.030, true), (0.080, false)] {
            let rig = WeakRig(.sockets, .near)
            await rig.start(history: 1000)
            rig.server.beforeReplay = delay
            _ = await comeBack(rig, missed: 500)
            await rig.until(10, step: 0.001) { !rig.pane.stream.isFenced }
            XCTAssertEqual(rig.pane.fed, covered ? 500 : 0, "\(delay)")
            await rig.clock.advance(by: 1)
            XCTAssertEqual(typed(rig), covered ? [] : ["\r"], "\(delay)")
            await rig.stop()
        }
    }

    // MARK: Output that doesn't stop

    /// A megabyte ends in a question. It looks like a flood for ten seconds, and nothing typed meanwhile
    /// may reach that question.
    func testALongReplayTakesNoInputBeforeItsEnd() async {
        for kind in Self.kinds {
            let rig = WeakRig(kind, .threeG)
            await rig.start(history: 1000)
            _ = await comeBack(rig, missed: 1_000_000)
            for _ in 0..<8 {
                await rig.clock.advance(by: 1)
                XCTAssertTrue(rig.pane.stream.isFenced, "\(kind)")
                rig.pane.stream.send(text: "\r")
            }
            await rig.until(30, step: 0.01) { !rig.pane.stream.isFenced }
            XCTAssertEqual(rig.pane.fed, 1_000_000, "\(kind)")
            await rig.clock.advance(by: 2)
            XCTAssertEqual(typed(rig), [], "\(kind)")
            rig.pane.stream.send(text: "y")
            await rig.clock.advance(by: 1)
            XCTAssertEqual(typed(rig), ["y"], "\(kind)")
            await rig.stop()
        }
    }

    /// Ctrl-C alone gets through once the pong has been out for a second under output: after a replay,
    /// a return and a lost control connection, and where the messages come more than a second apart.
    func testCtrlCPassesAFloodAndNothingElseDoes() async {
        // One is whole within a return's 2.5 s on the slower link too.
        await ctrlCPassesAFlood(of: 12_000) { _, _ in true }
    }

    /// The same with larger messages. On the slower link a return's patience ends before one of them is whole, and
    /// the socket with it, as it always did.
    func testCtrlCPassesAFloodOfLargerMessages() async {
        await ctrlCPassesAFlood(of: 20_000) { after, shape in after != .wake || shape.rate > LinkShape.weak.rate }
    }

    private enum After: CaseIterable { case park, wake, reconnect }

    private func ctrlCPassesAFlood(of messageBytes: Int, where applies: (After, LinkShape) -> Bool) async {
        for after in After.allCases {
            for shape in [LinkShape.threeG, .weak] where applies(after, shape) {
                let what = "\(after), \(shape.rate) bytes a second, messages of \(messageBytes)"
                let rig = WeakRig(.sockets, shape)
                await rig.start(history: 1000)
                rig.server.messageBytes = messageBytes
                let flood = 1_000_000
                switch after {
                case .park: _ = await comeBack(rig, missed: flood)
                case .wake:
                    rig.server.write(flood, in: "block:1")
                    rig.pane.stream.wake()
                case .reconnect: await reconnect(rig) { rig.server.write(flood, in: "block:1") }
                }
                let begins = rig.time - 1
                var asked: Double? { rig.sockets(of: rig.pane).last?.pings.last { $0.sent > begins }?.sent }
                // After a lost connection the fence goes up as the key is typed.
                await rig.until(60, step: 0.01) { asked != nil && (after == .reconnect || rig.pane.stream.isFenced) }
                let first = asked ?? 0
                rig.pane.stream.send(text: "\u{3}")
                await rig.clock.advance(by: 0.6)
                XCTAssertEqual(typed(rig), [], "\(what): too early")
                let before = rig.pane.fed
                await rig.until(20, step: 0.1) { rig.time > first + 1 && rig.pane.fed > before }
                XCTAssertTrue(rig.pane.stream.isFenced, what)
                rig.pane.stream.send(text: "rm x")
                rig.pane.stream.send(text: "\u{3}")
                rig.pane.stream.send(text: "\r")
                await rig.clock.advance(by: 5)
                XCTAssertEqual(typed(rig), ["\u{3}"], what)
                await rig.stop()
            }
        }
    }

    /// Without output in front of the pong, or over a pane that has shown nothing yet, it waits as any key.
    func testCtrlCWaitsWhereNothingFloods() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.start(history: 1000)
        rig.sockets(of: rig.pane)[0].flow.down.isStuck = true
        rig.pane.stream.wake()
        await rig.clock.advance(by: 1.5)
        rig.pane.stream.send(text: "\u{3}")
        await rig.clock.advance(by: 0.5)
        XCTAssertEqual(typed(rig), [])
        await rig.stop()
    }

    // MARK: An idle pane

    /// Nothing was missed: the Return goes, once. In the same house the wait is one short round trip more
    /// than the fence's quiet.
    func testAnIdlePaneTakesTheHeldReturn() async throws {
        for oneWay in [0.0025, 0.08, 0.1, 0.11] {
            let shape = oneWay < 0.01 ? LinkShape.near : LinkShape(oneWay: oneWay, rate: LinkShape.threeG.rate)
            let rig = WeakRig(.sockets, shape)
            await rig.start(history: 1000)
            _ = await comeBack(rig, missed: 0)
            // Before the program's silence to that Return is asked about.
            await rig.clock.advance(by: 2.5)
            let down = try XCTUnwrap(rig.pane.fence.last), asked = try XCTUnwrap(rig.sockets(of: rig.pane).last?.pings.first?.sent)
            XCTAssertFalse(down.up)
            // The ping leaves as the WELCOME comes.
            XCTAssertLessThanOrEqual(down.at - asked, shape.roundTrip + 0.041, "\(oneWay)")
            XCTAssertEqual(rig.sockets(of: rig.pane).last?.pings.count, 1, "\(oneWay)")
            XCTAssertEqual(typed(rig), ["\r"], "\(oneWay)")
            await rig.stop()
        }
    }

    // MARK: A socket that doesn't answer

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
        XCTAssertEqual(typed(rig), [], "the Return was typed too long ago")
        await rig.stop()
    }

    /// It answers no ping, and a small message every five seconds shows that it lives. A minute is enough.
    func testASocketThatNeverAnswersItsPingIsReplacedAfterAMinute() async throws {
        let rig = WeakRig(.sockets, .good)
        await rig.start(history: 1000)
        let resumes = rig.server.resumes
        _ = await comeBack(rig, missed: 0)
        await rig.until(10, step: 0.001) { rig.server.resumes == resumes + 1 }
        let first = try XCTUnwrap(rig.sockets(of: rig.pane).last)
        first.ignoresPings = true
        let t0 = rig.time
        for i in 0..<20 { rig.clock.after(Double(i) * 5 + 2) { rig.server.write(10, in: "block:1") } }
        await rig.until(100) { first.isOver }
        XCTAssertEqual(try XCTUnwrap(first.endedAt) - t0, 60, accuracy: 1)
        await rig.until(5) { !rig.pane.stream.isFenced }
        XCTAssertFalse(rig.pane.stream.isFenced)
        XCTAssertEqual(rig.server.resumes, resumes + 2)
        await rig.stop()
    }

    // MARK: A control connection that was lost and goes on

    /// Over HTTPS the data socket has a connection of its own. It is stalled as well, and what the
    /// program wrote meanwhile is stuck in it.
    func testAReturnTypedOfflineWaitsForAStalledDataSocket() async {
        let rig = WeakRig(.sockets, .good)
        await rig.start(history: 1000)
        await reconnect(rig) {
            rig.sockets(of: rig.pane)[0].flow.down.isStuck = true
            rig.server.write(500, in: "block:1")
            rig.pane.stream.send(text: "\r")
        }
        await rig.until(60) { rig.server.snapshots == 2 && !rig.pane.stream.isFenced }
        XCTAssertFalse(rig.pane.stream.isFenced)
        XCTAssertEqual(rig.server.refusals, [0x03], "what it swallowed comes with a new history only")
        await rig.clock.advance(by: 5)
        XCTAssertEqual(typed(rig), [])
        await rig.stop()
    }

    /// The data socket was never touched. A question came after the Return was typed: before the control
    /// connection was back, or in front of the pong. Without one the Return goes.
    func testAReturnTypedOfflineGoesOnlyIfNothingCameSince() async throws {
        enum Question: CaseIterable { case none, offline, behindTheWelcome }
        for shape in [LinkShape.near, .threeG] {
            for question in Question.allCases {
                let what = "\(question), \(shape.oneWay)"
                let rig = WeakRig(.sockets, shape)
                await rig.start(history: 1000)
                changeRoute(rig)
                let fences = rig.pane.fence.count
                await reconnect(rig) {
                    rig.pane.stream.send(text: "\r")
                    if question == .offline { rig.server.write(18, in: "block:1") }
                }
                // Its answer to the ping has not left yet.
                if question == .behindTheWelcome { rig.server.write(18, in: "block:1") }
                await rig.clock.advance(by: 3)
                XCTAssertEqual(typed(rig), question == .none ? ["\r"] : [], what)
                XCTAssertEqual(rig.sockets(of: rig.pane).last?.pings.filter { $0.sent > 10 }.count, 1, "\(what): one ping")
                XCTAssertEqual(rig.pane.fence.count - fences, 2, "\(what): one fence, from the Return on")
                XCTAssertFalse(rig.pane.stream.isFenced, what)
                if question == .none {
                    let ping = try XCTUnwrap(rig.sockets(of: rig.pane).last?.pings.last), down = try XCTUnwrap(rig.pane.fence.last)
                    // The sync's request leaves in the same turn, in front of it.
                    XCTAssertLessThan(down.at - ping.sent, shape.roundTrip + 0.01, "\(what): one round trip")
                    XCTAssertLessThan(down.at - (try XCTUnwrap(ping.pong)), 0.002, "\(what): and no quiet")
                }
                await rig.stop()
            }
        }
    }

    /// Four panes share a slow link, and each has a whole message in front of its pong: more than ten
    /// seconds, in which a socket shows nothing. None is given up.
    func testPanesThatShareASlowLinkKeepTheirSockets() async {
        for kind in Self.kinds {
            let rig = WeakRig(kind, LinkShape(oneWay: LinkShape.threeG.oneWay, rate: LinkShape.threeG.rate / 4))
            await rig.start(history: 1000, panes: 4)
            rig.server.messageBytes = WeakRexServer.mostInAMessage
            let sockets = rig.transport.panes.count
            await reconnect(rig)
            // Over SSH the panes' channels went with the connection, and what was written to them would be lost.
            await rig.until(5, step: 0.01) { rig.transport.panes.count == sockets + (kind == .sockets ? 0 : 4) && rig.panes.allSatisfy { $0.stream.isLive } }
            let t0 = rig.time
            for i in 1...4 { rig.server.write(WeakRexServer.mostInAMessage, in: "block:\(i)") }
            await rig.until(ReconnectPolicy.standard.connectDeadline + 0.3, step: 0.05) { false }
            if kind == .sockets {
                XCTAssertEqual(rig.panes.map(\.fed), [0, 0, 0, 0], "all were silent for one whole wait")
            }
            await rig.until(30, step: 0.05) { rig.panes.allSatisfy { $0.fed == WeakRexServer.mostInAMessage && !$0.stream.isFenced } }
            XCTAssertGreaterThan(rig.time - t0, ReconnectPolicy.standard.connectDeadline, "\(kind)")
            for pane in rig.panes {
                XCTAssertEqual(pane.fed, WeakRexServer.mostInAMessage, "\(kind)")
                XCTAssertFalse(pane.stream.isFenced, "\(kind)")
            }
            XCTAssertEqual(rig.transport.panes.count, sockets + (kind == .sockets ? 0 : 4), "\(kind)")
            await rig.stop()
        }
    }

    /// Over SSH the pong of a pane that comes back waits behind another pane's snapshot, far longer than a
    /// return's patience. The connection's own bytes say that it lives.
    func testAPongBehindAnotherPanesSnapshotIsWaitedFor() async throws {
        let rig = WeakRig(.channels, .weak)
        await rig.start(history: 1000, panes: 2)
        rig.server.snapshotBytes = 240_000
        rig.panes[1].stream.restart()
        await rig.until(20, step: 0.01) { rig.server.snapshots == 3 }
        let sockets = rig.transport.panes.count
        rig.pane.stream.wake()
        let socket = try XCTUnwrap(rig.sockets(of: rig.pane).last)
        await rig.until(60, step: 0.05) { !rig.pane.stream.isFenced }
        let ping = try XCTUnwrap(socket.pings.last)
        XCTAssertGreaterThan(try XCTUnwrap(ping.pong) - ping.sent, 20)
        XCTAssertFalse(rig.pane.stream.isFenced)
        XCTAssertFalse(socket.isOver)
        XCTAssertEqual(rig.transport.panes.count, sockets)
        await rig.stop()
    }
}
