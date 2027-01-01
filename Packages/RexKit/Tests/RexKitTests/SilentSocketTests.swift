import XCTest
@testable import RexKit

/// A data socket that died without a word, while the control connection works.
@MainActor
final class SilentSocketTests: XCTestCase {
    private func typed(_ rig: WeakRig) -> [String] { rig.server.typed.map(\.text) }

    /// At rest with one pane, whose socket then swallows all that the computer sends.
    private func dead(_ kind: WeakTransport.Kind = .sockets, _ shape: LinkShape = .threeG) async -> WeakRig {
        let rig = WeakRig(kind, shape)
        await rig.start(history: 1000)
        // The rig began on a better link, whose round trip says nothing of this one.
        rig.control.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
        await rig.clock.advance(by: 5)
        rig.sockets(of: rig.pane)[0].flow.down.isStuck = true
        return rig
    }

    // MARK: Typed text that nothing answers

    func testTypingFindsADeadSocketAndIsWrittenOnce() async {
        let rig = await dead()
        let t0 = rig.time
        rig.pane.stream.send(text: "a")
        await rig.until(60) { !rig.pane.stream.isCurrent }
        XCTAssertEqual(rig.time - t0, 6, accuracy: 0.5, "nothing more is typed blind")
        await rig.clock.advance(by: 1)
        rig.pane.stream.send(text: "b")
        await rig.until(60) { rig.sockets(of: rig.pane).count == 2 }
        XCTAssertEqual(rig.time - t0, 14, accuracy: 0.5)
        XCTAssertEqual(typed(rig), ["a"])
        await rig.until(10) { rig.pane.stream.isCurrent }
        await rig.clock.advance(by: 2)
        XCTAssertEqual(typed(rig), ["a", "b"])
        XCTAssertEqual(rig.server.resumes, 1)
        XCTAssertEqual(rig.server.snapshots, 1, "no history again")
        await rig.stop()
    }

    /// The longest way there is on this link: the waits follow its round trip.
    func testOnAWeakLinkTheWaitsFollowItsRoundTrip() async {
        let rig = WeakRig(.sockets, .weak)
        await rig.start(history: 1000)
        rig.control.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
        rig.pane.stream.wake()
        await rig.clock.advance(by: 10)
        rig.sockets(of: rig.pane)[0].flow.down.isStuck = true
        rig.pane.stream.send(text: "a")
        let t0 = rig.time
        await rig.until(60) { !rig.pane.stream.isCurrent }
        XCTAssertEqual(rig.time - t0, 17, accuracy: 0.5, "twice six round trips")
        await rig.until(60) { rig.sockets(of: rig.pane).count == 2 }
        XCTAssertEqual(rig.time - t0, 24, accuracy: 1.5)
        await rig.clock.advance(by: 10)
        XCTAssertEqual(typed(rig), ["a"])
        await rig.stop()
    }

    /// A password prompt says nothing to a key: one ping at most for each wait, and never a fence.
    func testASilentProgramCostsAPingAndNoFence() async {
        for kind in [WeakTransport.Kind.sockets, .channels] {
            let rig = WeakRig(kind, .threeG)
            await rig.start(history: 1000)
            let pings = rig.sockets(of: rig.pane)[0].pings.count, count = rig.pane.stream.fenceCount
            for _ in 0..<20 {
                rig.pane.stream.send(text: "x")
                await rig.clock.advance(by: 0.5)
                XCTAssertTrue(rig.pane.stream.isCurrent, "\(kind)")
            }
            await rig.clock.advance(by: 30)
            XCTAssertEqual(rig.sockets(of: rig.pane).count, 1, "\(kind)")
            XCTAssertEqual(rig.pane.stream.fenceCount, count, "\(kind)")
            XCTAssertLessThanOrEqual(rig.sockets(of: rig.pane)[0].pings.count - pings, 4, "\(kind)")
            XCTAssertEqual(typed(rig).count, 20, "\(kind)")
            await rig.stop()
        }
    }

    /// A program that answers costs nothing but the one wait.
    func testAProgramThatAnswersIsNeverAsked() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.start(history: 1000)
        let pings = rig.sockets(of: rig.pane)[0].pings.count
        for _ in 0..<40 {
            rig.pane.stream.send(text: "x")
            rig.server.write(3, in: "block:1")
            await rig.clock.advance(by: 0.25)
            XCTAssertLessThanOrEqual(rig.pane.silenceWaits, 1)
        }
        await rig.clock.advance(by: 30)
        XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.count, pings)
        XCTAssertEqual(rig.pane.silenceWaits, 0)
        await rig.stop()
    }

    /// Messages of 64 KB take 8 s each at 8 KB/s, and nothing shows of one before it is whole.
    func testASlowMessageIsNotASilentSocket() async {
        for (panes, bytes) in [(1, 200_000), (2, 200_000)] {
            let rig = WeakRig(.sockets, .weak)
            await rig.start(history: 1000, panes: panes)
            rig.server.messageBytes = WeakRexServer.mostInAMessage
            for i in 1...panes { rig.server.write(bytes, in: "block:\(i)") }
            for _ in 0..<60 {
                for p in rig.panes { p.stream.send(text: "x") }
                await rig.clock.advance(by: 1)
            }
            await rig.clock.advance(by: 30)
            for p in rig.panes {
                XCTAssertEqual(rig.sockets(of: p).count, 1, "\(panes) panes")
                XCTAssertEqual(p.fed, bytes, "\(panes) panes")
            }
            XCTAssertEqual(rig.attempts.count, 1)
            await rig.stop()
        }
    }

    func testASocketThatIsNotReadIsNotSilent() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.start(history: 1000)
        for before in [0.0, 1, 4, 7, 12] {
            rig.pane.stream.send(text: "x")
            await rig.clock.advance(by: before)
            rig.pane.stream.pauseReading()
            rig.server.write(5000, in: "block:1")
            await rig.clock.advance(by: 40)
            rig.pane.stream.resumeReading()
            await rig.clock.advance(by: 30)
            XCTAssertEqual(rig.sockets(of: rig.pane).count, 1, "paused \(before) s after the key")
            XCTAssertTrue(rig.pane.stream.isCurrent, "\(before)")
        }
        await rig.stop()
    }

    /// The whole link is gone for a while: that is no proof against one socket.
    func testALinkThatIsOutDropsNoSocketForItsSilence() async {
        for out in [8.0, 12, 15] {
            let rig = WeakRig(.sockets, .threeG, expensive: true)
            await rig.start(history: 1000)
            rig.link.isOut = true
            rig.pane.stream.send(text: "a")
            await rig.clock.advance(by: out)
            rig.link.isOut = false
            // Before the control connection's own check of the key's answer ends.
            await rig.clock.advance(by: 29 - out)
            XCTAssertEqual(rig.drops.count, 0)
            XCTAssertEqual(rig.sockets(of: rig.pane).count, 1, "out for \(out) s")
            XCTAssertLessThanOrEqual(typed(rig).count, 1)
            await rig.stop()
        }
    }

    /// Over SSH one link carries everything: it dies as a whole, and the control connection finds that.
    func testOverSSHTheControlConnectionEndsASilentLink() async {
        let rig = await dead(.channels)
        rig.pane.stream.send(text: "a")
        await rig.until(60) { !rig.pane.stream.isCurrent }
        await rig.until(60) { rig.sockets(of: rig.pane).count == 2 }
        XCTAssertEqual(rig.drops.count, 1)
        XCTAssertEqual(rig.server.resumes, 1)
        XCTAssertEqual(typed(rig), ["a"])
        await rig.stop()
    }

    /// Whatever ends the socket's use ends its watch.
    func testNothingIsAskedOnceThePaneOrTheAppLeft() async {
        let ways: [(String, (WeakRig) -> Void)] = [
            ("park", { $0.pane.stream.park() }), ("stop", { $0.pane.stream.stop() }),
            ("background", { $0.control.enteredBackground() }),
        ]
        for (name, leave) in ways {
            for after in [1.0, 4, 7] {
                let rig = await dead()
                rig.pane.stream.send(text: "a")
                await rig.clock.advance(by: after)
                leave(rig)
                await rig.clock.advance(by: 0.1)
                let pings = rig.sockets(of: rig.pane)[0].pings.count
                XCTAssertEqual(rig.pane.silenceWaits, 0, "\(name) after \(after) s")
                await rig.clock.advance(by: 40)
                XCTAssertEqual(rig.sockets(of: rig.pane).count, 1, "\(name) after \(after) s")
                XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.count, pings, "\(name) after \(after) s")
                await rig.stop()
            }
        }
    }

    // MARK: A pane that comes back warm

    /// As `TerminalHost.unwarm` calls it: `claims` as for a fitted pane whose claim lapsed.
    private func comeBack(_ rig: WeakRig, claims: Bool = false) {
        rig.pane.stream.returnedWarm()
        if claims { rig.pane.stream.returned() }
    }

    func testAWarmPaneWhoseSocketDiedTakesNothingBlind() async {
        for claims in [false, true] {
            let rig = await dead()
            await rig.clock.advance(by: 10)
            let t0 = rig.time
            comeBack(rig, claims: claims)
            rig.pane.stream.send(text: "a")
            await rig.clock.advance(by: 5)
            XCTAssertEqual(typed(rig), [], "held: nobody knows what the program shows")
            await rig.until(60) { rig.sockets(of: rig.pane).count == 2 }
            XCTAssertEqual(rig.time - t0, 11, accuracy: 0.7)
            await rig.until(20) { rig.pane.stream.isCurrent }
            XCTAssertEqual(rig.server.snapshots, 1)
            await rig.stop()
        }
    }

    /// One round trip for a key typed at once, and nobody sees anything if none is.
    func testAWarmPaneThatWasQuietIsAskedOnce() async {
        for (claims, types) in [(false, false), (false, true), (true, true)] {
            let rig = WeakRig(.sockets, .threeG)
            await rig.start(history: 1000)
            let shown = rig.pane.fence.count, pings = rig.sockets(of: rig.pane)[0].pings.count
            comeBack(rig, claims: claims)
            if types { rig.pane.stream.send(text: "a") }
            await rig.clock.advance(by: 0.1)
            XCTAssertEqual(typed(rig), [])
            await rig.clock.advance(by: 0.5)
            XCTAssertTrue(rig.pane.stream.isCurrent)
            XCTAssertEqual(typed(rig), types ? ["a"] : [])
            if !types, !claims { XCTAssertEqual(rig.pane.fence.count, shown, "quiet") }
            await rig.clock.advance(by: 30)
            XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.count, pings + (types ? 2 : 1), "the second is the key's own")
            XCTAssertEqual(rig.sockets(of: rig.pane).count, 1)
            await rig.stop()
        }
    }

    func testAWarmPaneThatJustHeardSomethingIsNotAsked() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.start(history: 1000)
        rig.server.write(10, in: "block:1")
        await rig.clock.advance(by: 9)
        let pings = rig.sockets(of: rig.pane)[0].pings.count
        comeBack(rig)
        XCTAssertTrue(rig.pane.stream.isCurrent)
        rig.pane.stream.send(text: "a")
        await rig.clock.advance(by: 0.2)
        XCTAssertEqual(typed(rig), ["a"])
        XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.count, pings)
        await rig.stop()
    }

    // MARK: A history that stops arriving

    /// This server resends what was lost on its way; Rex refuses that RESUME, and a fresh start follows.
    func testAHistoryThatFellSilentIsResumed() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.start(history: 1000)
        rig.server.messageBytes = WeakRexServer.mostInAMessage
        rig.server.snapshotBytes = 300_000
        rig.pane.stream.restart()
        await rig.until(20) { rig.pane.snapshotsBegun == 2 }
        rig.sockets(of: rig.pane)[1].flow.down.isStuck = true
        let t0 = rig.time
        await rig.until(120) { rig.sockets(of: rig.pane).count == 3 }
        XCTAssertEqual(rig.time - t0, 30.5, accuracy: 1)
        await rig.until(30) { rig.pane.snapshotEnds.count == 2 }
        XCTAssertEqual(rig.pane.snapshotEnds.count, 2, "the rest of the same history")
        XCTAssertEqual(rig.server.snapshots, 2)
        await rig.stop()
    }

    /// 400 KB at 8 KB/s, in messages that take 8 s each, and for two panes at once.
    func testASlowHistoryIsNeverCut() async {
        for panes in [1, 2] {
            let rig = WeakRig(.sockets, .weak)
            await rig.start(history: 1000, panes: panes)
            rig.server.snapshotBytes = 400_000
            for p in rig.panes { p.stream.restart() }
            await rig.until(200, step: 1) { rig.panes.allSatisfy { $0.snapshotEnds.count == 2 } }
            for p in rig.panes {
                XCTAssertEqual(p.snapshotEnds.count, 2, "\(panes) panes")
                XCTAssertEqual(rig.sockets(of: p).count, 2, "\(panes) panes")
                XCTAssertEqual(rig.sockets(of: p)[1].pings.filter { $0.sent < p.snapshotEnds[1] }.count, 0, "nobody asks a pane that loads")
                XCTAssertEqual(p.silenceWaits, 0, "no wait is left")
            }
            await rig.stop()
        }
    }

    func testAHistoryThatIsNotReadIsNotSilent() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.start(history: 1000)
        rig.server.snapshotBytes = 300_000
        rig.pane.stream.restart()
        await rig.until(20) { rig.pane.snapshotsBegun == 2 }
        rig.pane.stream.pauseReading()
        await rig.clock.advance(by: 100)
        rig.pane.stream.resumeReading()
        await rig.clock.advance(by: 20)
        XCTAssertEqual(rig.sockets(of: rig.pane).count, 2)
        XCTAssertEqual(rig.pane.snapshotEnds.count, 2)
        await rig.stop()
    }

    /// Nothing waits in the background, and the time there is no silence.
    func testAHistoryIsNotJudgedInTheBackground() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.start(history: 1000)
        rig.server.snapshotBytes = 300_000
        rig.pane.stream.restart()
        await rig.until(20) { rig.pane.snapshotsBegun == 2 }
        rig.link.isOut = true
        rig.control.enteredBackground()
        await rig.clock.advance(by: 0.1)
        XCTAssertEqual(rig.pane.silenceWaits, 0)
        await rig.clock.advance(by: 50)
        XCTAssertEqual(rig.sockets(of: rig.pane).count, 2)
        await rig.stop()
    }
}
