import XCTest
@testable import RexKit

/// A data socket that died without a word, while the control connection works.
@MainActor
final class SilentSocketTests: XCTestCase {
    private func typed(_ rig: WeakRig) -> [String] { rig.server.typed.map(\.text) }

    /// At rest with its panes, and the first one's socket then swallows all that the computer sends.
    private func dead(_ kind: WeakTransport.Kind = .sockets, _ shape: LinkShape = .threeG, panes: Int = 1) async -> WeakRig {
        let rig = WeakRig(kind, shape)
        await rig.measured(panes: panes)
        swallow(rig)
        return rig
    }

    private func swallow(_ rig: WeakRig) { rig.sockets(of: rig.pane).last!.flow.down.isStuck = true }

    /// As many bytes a second as a phone's plan has left once its data is used up, and a short way: its round
    /// trips alone say that it is fast.
    private static let thin = LinkShape(oneWay: 0.02, rate: 8192)

    // MARK: Typed text that nothing answers

    /// Three seconds for the program, three for its ping, and the socket has the patience of any check.
    func testTypingFindsADeadSocketAndIsWrittenOnce() async {
        for (shape, panes, ends) in [(LinkShape.good, 1, 23.0), (.good, 2, 23), (.threeG, 1, 23.2)] {
            let rig = await dead(.sockets, shape, panes: panes), what = "\(shape.oneWay) s, \(panes) panes"
            let t0 = rig.time
            rig.pane.stream.send(text: "a")
            await rig.until(60) { !rig.pane.stream.isCurrent }
            XCTAssertEqual(rig.time - t0, 6, accuracy: 0.5, "nothing more is typed blind, \(what)")
            await rig.clock.advance(by: 1)
            rig.pane.stream.send(text: "b")
            await rig.until(60) { rig.sockets(of: rig.pane)[0].isOver }
            XCTAssertEqual(rig.time - t0, ends, accuracy: 0.5, what)
            XCTAssertEqual(typed(rig), ["a"], what)
            await rig.until(10) { rig.pane.stream.isCurrent }
            await rig.clock.advance(by: 2)
            XCTAssertEqual(typed(rig).first, "a", what)
            XCTAssertEqual(typed(rig).count + rig.pane.notices.count, 2, "sent after all or said to be lost, \(what)")
            XCTAssertEqual(rig.server.resumes, 1, what)
            XCTAssertEqual(rig.server.snapshots, panes, "no history again, \(what)")
            await rig.stop()
        }
    }

    /// Who types on sees the fence with the first key behind it, and is told once, after the connect deadline, that
    /// nothing was sent. Until then it may still go.
    func testWhoTypesOnAtADeadSocketIsTold() async {
        // A key every 0.1 s: the next one always leaves before the last is answered.
        for (expensive, deadline, pause) in [(false, 10.0, 0.3), (true, 15, 0.3), (false, 10, 0.1)] {
            let rig = WeakRig(.sockets, .threeG, expensive: expensive)
            await rig.measured()
            swallow(rig)
            let t0 = rig.time
            var shown: Double?, told: Double?, sent = 0
            while rig.sockets(of: rig.pane).count == 1, rig.time - t0 < 60 {
                let begun = shown != nil
                rig.pane.stream.send(text: "a")
                await rig.clock.advance(by: pause)
                if !begun { sent = typed(rig).count }
                if shown == nil, rig.pane.fence.last?.up == true { shown = rig.time - t0 }
                if told == nil, !rig.pane.notices.isEmpty { told = rig.time - t0 }
            }
            XCTAssertEqual(shown ?? 0, 6.3, accuracy: 0.7, "expensive: \(expensive), a key every \(pause) s")
            XCTAssertEqual((told ?? 0) - (shown ?? 0), deadline, accuracy: 0.7)
            XCTAssertEqual(rig.pane.notices, [.stillReconnecting])
            XCTAssertLessThanOrEqual(typed(rig).count, sent + 1, "nothing leaves behind the fence")
            await rig.stop()
        }
    }

    /// The longest way there is on this link: the waits follow its round trip, and the drop doesn't.
    func testOnAWeakLinkTheWaitsFollowItsRoundTrip() async {
        let rig = await dead(.sockets, .weak)
        rig.pane.stream.send(text: "a")
        let t0 = rig.time
        await rig.until(60) { !rig.pane.stream.isCurrent }
        XCTAssertEqual(rig.time - t0, 1.4 + 17, accuracy: 0.5, "the key's own trip, then twice six round trips")
        await rig.until(60) { rig.sockets(of: rig.pane)[0].isOver }
        XCTAssertEqual(rig.time - t0, 1.4 + 8.5 + 20, accuracy: 0.7)
        await rig.clock.advance(by: 10)
        XCTAssertEqual(typed(rig), ["a"])
        await rig.stop()
    }

    /// Where six round trips are longer than any patience the socket still has all of that.
    func testAVeryLongWayShortensNothing() async {
        let rig = WeakRig(.sockets, LinkShape(oneWay: 1.9, rate: 2 * 1024 * 1024))
        await rig.start(history: 1000)
        rig.control.pathChanged(satisfied: true, expensive: false, interfaceChanged: true)
        // The program has nothing to say: the ping that this costs measures the way.
        rig.pane.stream.send(text: "a")
        await rig.clock.advance(by: 20)
        let socket = rig.sockets(of: rig.pane)[0], asked = rig.transport.controls[0].pings.count
        swallow(rig)
        rig.pane.stream.send(text: "b")
        let pings = socket.pings.count
        await rig.until(60) { socket.pings.count > pings }
        let t0 = rig.time
        await rig.until(60) { rig.sockets(of: rig.pane).count == 2 }
        XCTAssertGreaterThanOrEqual(rig.time - t0, 20)
        XCTAssertLessThanOrEqual(rig.transport.controls[0].pings.count - asked, 1 + Int((rig.time - t0) / 30), "the keepalive")
        await rig.stop()
    }

    /// A key at four seconds makes the program ask something, and what it asks is behind the first ping's pong.
    /// The fence went up after that ping left, so its pong lets nothing go.
    func testAPongFromBeforeTheFenceLetsNothingGo() async {
        let rig = await dead()
        rig.pane.stream.send(text: "a")
        await rig.clock.advance(by: 4)
        rig.pane.stream.send(text: "b")
        await rig.clock.advance(by: 0.3)
        rig.server.write(3000, in: "block:1")
        await rig.until(5) { !rig.pane.stream.isCurrent }
        rig.pane.stream.send(text: "\r")
        rig.sockets(of: rig.pane)[0].flow.down.isStuck = false
        await rig.clock.advance(by: 3)
        XCTAssertEqual(typed(rig), ["a", "b"])
        XCTAssertEqual(rig.pane.notices, [.paneChanged])
        XCTAssertTrue(rig.pane.stream.isCurrent)
        XCTAssertEqual(rig.sockets(of: rig.pane).count, 1)
        await rig.stop()
    }

    /// The write that is out as the fence goes up may still change the screen: what counts is the pong to a ping
    /// from after its answer.
    func testAWriteThatIsOutAsTheFenceGoesUpIsAskedAfterToo() async {
        let rig = await dead()
        rig.pane.stream.send(text: "a")
        await rig.until(5) { rig.pane.watchWaits == 1 }
        let control = rig.transport.controls[0].flow
        await rig.clock.advance(by: 5.9)
        control.up.isStuck = true
        rig.pane.stream.send(text: "b")
        await rig.until(5) { !rig.pane.stream.isCurrent }
        rig.pane.stream.send(text: "\r")
        rig.sockets(of: rig.pane)[0].flow.down.isStuck = false
        await rig.clock.advance(by: 0.15)
        control.up.isStuck = false
        await rig.until(2, step: 0.01) { typed(rig).count == 2 }
        rig.server.write(3000, in: "block:1")
        await rig.clock.advance(by: 3)
        XCTAssertEqual(typed(rig), ["a", "b"])
        XCTAssertEqual(rig.pane.notices, [.paneChanged])
        await rig.stop()
    }

    /// Another check in the middle of the watch ends it, and the next key begins one.
    func testACheckInBetweenDoesNotEndTheWatchForGood() async {
        for after in [1.0, 2.9, 4] {
            let rig = WeakRig(.sockets, .threeG)
            await rig.measured()
            rig.pane.stream.send(text: "a")
            await rig.clock.advance(by: after)
            rig.pane.stream.controlLate()
            await rig.clock.advance(by: 8)
            XCTAssertTrue(rig.pane.stream.isCurrent, "\(after)")
            swallow(rig)
            rig.pane.stream.send(text: "b")
            await rig.clock.advance(by: 7)
            XCTAssertFalse(rig.pane.stream.isCurrent, "\(after)")
            await rig.stop()
        }
    }

    /// Nothing watches text that is still in the queue or on its way: 64 KB take 8 s up this link, whatever the
    /// program says to them.
    func testALongPasteIsNoSilence() async {
        for kind in [WeakTransport.Kind.sockets, .channels] {
            for echoes in [false, true] {
                let rig = WeakRig(kind, LinkShape(oneWay: 0.1, rate: 8192)), what = "\(kind), echoes: \(echoes)"
                await rig.measured()
                let text = String(repeating: "0123456789abcde\n", count: 12 * 1024), fences = rig.pane.stream.fenceCount
                rig.pane.stream.send(text: text)
                rig.pane.stream.send(text: "x")
                for _ in 0..<80 {
                    let had = typed(rig).count
                    await rig.clock.advance(by: 1)
                    if echoes, typed(rig).count > had { rig.server.write(4000, in: "block:1") }
                }
                XCTAssertEqual(typed(rig).joined(), text + "x", what)
                XCTAssertEqual(rig.pane.stream.fenceCount, fences, what)
                XCTAssertEqual(rig.pane.notices, [], what)
                XCTAssertEqual(rig.sockets(of: rig.pane).count, 1, what)
                XCTAssertEqual(rig.drops, [], what)
                let last = rig.server.typed.last?.at ?? 0
                XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.contains { $0.sent > last }, !echoes, "the last answer is watched, \(what)")
                await rig.stop()
            }
        }
    }

    /// A password prompt says nothing to a key: one ping at most for each wait, and never a fence.
    func testASilentProgramCostsAPingAndNoFence() async {
        for kind in [WeakTransport.Kind.sockets, .channels] {
            let rig = WeakRig(kind, .threeG)
            await rig.measured()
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
            XCTAssertGreaterThan(rig.sockets(of: rig.pane)[0].pings.count, pings, "\(kind)")
            XCTAssertEqual(typed(rig).count, 20, "\(kind)")
            await rig.stop()
        }
    }

    /// A program that answers costs nothing but the one wait.
    func testAProgramThatAnswersIsNeverAsked() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.measured()
        let pings = rig.sockets(of: rig.pane)[0].pings.count
        for _ in 0..<40 {
            rig.pane.stream.send(text: "x")
            rig.server.write(3, in: "block:1")
            await rig.clock.advance(by: 0.25)
            XCTAssertLessThanOrEqual(rig.pane.watchWaits, 1)
        }
        await rig.clock.advance(by: 30)
        XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.count, pings)
        XCTAssertEqual(rig.pane.watchWaits, 0)
        rig.pane.stream.send(text: "x")
        await rig.clock.advance(by: 5)
        XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.count, pings + 1, "the one key it didn't answer")
        await rig.stop()
    }

    /// Messages of 64 KB take 8 s each at 8 KB/s, and nothing shows of one before it is whole. Panes that share the
    /// link wait for each other's, and a question on the control connection is answered at once all the same.
    func testASlowMessageIsNotASilentSocket() async {
        for (shape, panes) in [(LinkShape.weak, 1), (.weak, 2), (.weak, 4), (Self.thin, 1), (Self.thin, 2), (Self.thin, 4)] {
            let rig = WeakRig(.sockets, shape), what = "\(shape.oneWay) s, \(panes) panes"
            await rig.measured(panes: panes)
            rig.server.messageBytes = WeakRexServer.mostInAMessage
            for i in 1...panes { rig.server.write(200_000, in: "block:\(i)") }
            for _ in 0..<(30 * panes) {
                for p in rig.panes { p.stream.send(text: "x") }
                await rig.clock.advance(by: 1)
            }
            await rig.clock.advance(by: 30)
            for p in rig.panes {
                XCTAssertEqual(rig.sockets(of: p).count, 1, what)
                XCTAssertEqual(p.fed, 200_000, what)
            }
            XCTAssertEqual(rig.attempts.count, 1, what)
            await rig.stop()
        }
    }

    /// One pane, and a large answer on the control connection beside its message.
    func testALargeAnswerBesideTheMessageIsNotASilentSocket() async {
        let rig = WeakRig(.sockets, Self.thin)
        await rig.measured()
        rig.server.messageBytes = WeakRexServer.mostInAMessage
        rig.server.replyBytes["block_creator.list"] = 90_000
        rig.server.write(65_536, in: "block:1")
        rig.pane.stream.send(text: "x")
        await rig.clock.advance(by: 1)
        Task { _ = try? await rig.control.call("block_creator.list") }
        await rig.clock.advance(by: 40)
        XCTAssertEqual(rig.sockets(of: rig.pane).count, 1)
        XCTAssertEqual(rig.pane.fed, 65_536)
        await rig.stop()
    }

    /// Four panes with a message each on the slowest link: none shows before 32 s.
    func testAPaneAmongFourThatWriteIsNotASilentSocket() async {
        let rig = WeakRig(.sockets, Self.thin)
        await rig.measured(panes: 4)
        rig.server.messageBytes = WeakRexServer.mostInAMessage
        for i in 1...4 { rig.server.write(65_536, in: "block:\(i)") }
        for p in rig.panes { p.stream.send(text: "x") }
        await rig.clock.advance(by: 45)
        for p in rig.panes {
            XCTAssertEqual(rig.sockets(of: p).count, 1)
            XCTAssertEqual(p.fed, 65_536)
        }
        await rig.stop()
    }

    /// A guard: it fails only where a check runs while nobody reads.
    func testGuardThatASocketThatIsNotReadIsNotSilent() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.measured()
        for before in [0.0, 1, 4, 7, 12] {
            rig.pane.stream.send(text: "x")
            await rig.clock.advance(by: before)
            rig.pane.stream.pauseReading()
            rig.server.write(5000, in: "block:1")
            let asked = rig.transport.controls[0].pings.count
            await rig.clock.advance(by: 25)
            XCTAssertEqual(rig.transport.controls[0].pings.count, asked, "nobody is asked, paused \(before) s after the key")
            await rig.clock.advance(by: 15)
            rig.pane.stream.resumeReading()
            await rig.clock.advance(by: 30)
            XCTAssertEqual(rig.sockets(of: rig.pane).count, 1, "paused \(before) s after the key")
            XCTAssertTrue(rig.pane.stream.isCurrent, "\(before)")
        }
        await rig.stop()
    }

    /// The same with the question still open as reading stops, behind a fence or before one, for longer than any check
    /// lasts: nothing is asked meanwhile, and the wait begins anew.
    func testAnOpenQuestionWaitsForReadingToGoOn() async {
        for before in [4.0, 7] {
            let rig = await dead(.sockets, .good)
            rig.pane.stream.send(text: "x")
            await rig.clock.advance(by: before)
            XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.last.map { $0.pong == nil }, true, "a ping is out, \(before)")
            XCTAssertEqual(rig.pane.stream.isCurrent, before < 6, "\(before)")
            rig.pane.stream.pauseReading()
            let asked = rig.transport.controls[0].pings.count
            rig.server.write(9000, in: "block:1")
            rig.sockets(of: rig.pane)[0].flow.down.isStuck = false
            await rig.clock.advance(by: 20)
            XCTAssertEqual(rig.transport.controls[0].pings.count, asked, "\(before)")
            await rig.clock.advance(by: 50)
            rig.pane.stream.resumeReading()
            await rig.clock.advance(by: 5)
            XCTAssertEqual(rig.sockets(of: rig.pane).count, 1, "\(before)")
            XCTAssertTrue(rig.pane.stream.isCurrent, "\(before)")
            XCTAssertEqual(rig.pane.fed, 9000, "\(before)")
            await rig.stop()
        }
    }

    /// The whole link is gone for a while, right after the key was answered. Each connection recovers in its own
    /// time, the data socket's as late as 18 s: that is no proof against it.
    func testALinkThatIsOutDropsNoSocketForItsSilence() async {
        for shape in [LinkShape.threeG, .good] {
            for out in [4.0, 5.7, 8, 12, 14] {
                let rig = WeakRig(.sockets, shape), what = "\(shape.oneWay) s, out for \(out) s"
                await rig.measured()
                rig.pane.stream.send(text: "a")
                await rig.clock.advance(by: 0.5)
                rig.link.losesAll = true
                await rig.clock.advance(by: out)
                rig.link.losesAll = false
                await rig.clock.advance(by: 30)
                XCTAssertEqual(rig.drops, [], what)
                XCTAssertEqual(rig.sockets(of: rig.pane).count, 1, what)
                XCTAssertTrue(rig.pane.stream.isCurrent, what)
                rig.pane.stream.send(text: "b")
                await rig.clock.advance(by: 1)
                XCTAssertEqual(typed(rig), ["a", "b"], what)
                await rig.stop()
            }
        }
    }

    /// The same as the key leaves. Its answer is the control connection's to wait for, and that one's time is up before
    /// it recovers: it is replaced, and the pane's socket with it. The key is in the program once all the same, and the
    /// pane goes on where it was.
    func testALinkThatIsOutAsAKeyLeavesKeepsTheKey() async {
        for shape in [LinkShape.threeG, .good] {
            for out in [8.0, 10, 12] {
                let rig = WeakRig(.sockets, shape), what = "\(shape.oneWay) s, out for \(out) s"
                await rig.measured()
                rig.link.losesAll = true
                rig.pane.stream.send(text: "a")
                await rig.clock.advance(by: out)
                rig.link.losesAll = false
                await rig.clock.advance(by: 30)
                XCTAssertEqual(typed(rig), ["a"], what)
                XCTAssertEqual(rig.drops.count, 1, what)
                XCTAssertEqual(rig.server.snapshots, 1, what)
                XCTAssertTrue(rig.pane.stream.isCurrent, what)
                rig.pane.stream.send(text: "b")
                await rig.clock.advance(by: 1)
                XCTAssertEqual(typed(rig), ["a", "b"], what)
                await rig.stop()
            }
        }
    }

    /// Only the control connection died, with a key out. The pane's socket is well, and no reason to wait longer.
    func testAHealthyPaneKeepsNoDeadControlConnection() async {
        for panes in [1, 2] {
            let rig = WeakRig(.sockets, .good)
            await rig.measured(panes: panes)
            rig.transport.controls[0].flow.down.isStuck = true
            let t0 = rig.time
            rig.pane.stream.send(text: "a")
            await rig.until(60) { !rig.drops.isEmpty }
            XCTAssertEqual(rig.time - t0, 15, accuracy: 0.5, "\(panes) panes")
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
                XCTAssertEqual(rig.pane.watchWaits, 0, "\(name) after \(after) s")
                await rig.clock.advance(by: 40)
                XCTAssertEqual(rig.sockets(of: rig.pane).count, 1, "\(name) after \(after) s")
                XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.count, pings, "\(name) after \(after) s")
                await rig.stop()
            }
        }
    }

    /// Typed at, left, and back while the control connection lives. Whoever is told of the return first, the socket is
    /// replaced a moment after that connection's answer, or after the return's own wait where the answer came before.
    func testAReturnFindsADeadSocketThatWasTypedAt() async {
        for (after, away) in [(2.0, 30.0), (4, 5), (7, 5)] {
            for first in ["pane", "control", "answer"] {
                let rig = await dead(), what = "\(first) first, typed \(after) s before, away for \(away) s"
                rig.pane.stream.send(text: "a")
                await rig.clock.advance(by: after)
                rig.control.enteredBackground()
                await rig.clock.advance(by: away)
                if first == "pane" { rig.pane.stream.wake() }
                rig.control.wake()
                if first == "answer" { await rig.until(5, step: 0.02) { !rig.control.awaitsVerdict } }
                if first != "pane" { rig.pane.stream.wake() }
                await rig.until(5, step: 0.02) { !rig.control.awaitsVerdict }
                let t0 = rig.time
                await rig.until(30, step: 0.02) { rig.sockets(of: rig.pane)[0].isOver }
                XCTAssertEqual(rig.time - t0, first == "answer" ? 2.5 : 0.5, accuracy: 0.1, what)
                await rig.until(10) { rig.pane.stream.isCurrent }
                XCTAssertTrue(rig.pane.stream.isCurrent, what)
                XCTAssertEqual(typed(rig), ["a"], what)
                XCTAssertEqual(rig.server.resumes, 1, what)
                await rig.stop()
            }
        }
    }

    /// Over SSH the control connection's answer comes on the same connection, and is no sign of the pane's channel.
    func testAReturnFindsADeadChannelAsSoon() async {
        let rig = WeakRig(.channels, .threeG)
        await rig.measured()
        rig.sockets(of: rig.pane)[0].ignoresPings = true
        rig.control.enteredBackground()
        await rig.clock.advance(by: 5)
        rig.pane.stream.wake()
        rig.control.wake()
        await rig.until(5, step: 0.02) { !rig.control.awaitsVerdict }
        let t0 = rig.time
        await rig.until(30, step: 0.02) { rig.sockets(of: rig.pane)[0].isOver }
        XCTAssertEqual(rig.time - t0, 0.5, accuracy: 0.1)
        await rig.until(10) { rig.pane.stream.isCurrent }
        XCTAssertTrue(rig.pane.stream.isCurrent)
        XCTAssertEqual(rig.server.resumes, 1)
        XCTAssertEqual(rig.drops, [])
        await rig.stop()
    }

    /// Alone dead on a connection that brings something for another pane all the time: the pong could be behind that,
    /// so the channel is kept for as long as a check lasts, and no longer.
    func testAReturnEndsADeadChannelBesideABusyOne() async {
        let rig = WeakRig(.channels, .threeG)
        await rig.measured(panes: 2)
        let socket = rig.sockets(of: rig.pane)[0]
        socket.ignoresPings = true
        rig.control.enteredBackground()
        await rig.clock.advance(by: 5)
        for pane in rig.panes { pane.stream.wake() }
        rig.control.wake()
        await rig.until(5, step: 0.02) { !rig.control.awaitsVerdict }
        let t0 = rig.time
        while !socket.isOver, rig.time - t0 < 90 {
            rig.server.write(100, in: "block:2")
            await rig.clock.advance(by: 1)
        }
        XCTAssertEqual(rig.time - t0, 60, accuracy: 1.5)
        await rig.until(10) { rig.pane.stream.isCurrent }
        XCTAssertTrue(rig.pane.stream.isCurrent)
        XCTAssertEqual(rig.sockets(of: rig.panes[1]).count, 1)
        XCTAssertEqual(rig.drops, [])
        await rig.stop()
    }

    // MARK: A pane that comes back warm

    /// As `TerminalHost.unwarm` calls it: `claims` as for a fitted pane whose claim lapsed.
    private func comeBack(_ rig: WeakRig, claims: Bool = false) {
        rig.pane.stream.returnedWarm()
        if claims { rig.pane.stream.returned() }
    }

    func testAWarmPaneWhoseSocketDiedTakesNothingBlind() async {
        for (claims, panes) in [(false, 1), (true, 1), (false, 4)] {
            let rig = await dead(panes: panes)
            await rig.clock.advance(by: 10)
            let t0 = rig.time
            comeBack(rig, claims: claims)
            rig.pane.stream.send(text: "a")
            await rig.clock.advance(by: 5)
            XCTAssertEqual(typed(rig), [], "held: nobody knows what the program shows")
            await rig.until(60) { rig.sockets(of: rig.pane)[0].isOver }
            XCTAssertEqual(rig.time - t0, 20, accuracy: 0.5, "\(panes) panes: nobody typed at this socket")
            await rig.until(20) { rig.pane.stream.isCurrent }
            XCTAssertEqual(rig.server.snapshots, panes)
            await rig.stop()
        }
    }

    /// One round trip for a key typed at once, and nobody sees anything if none is.
    func testAWarmPaneThatWasQuietIsAskedOnce() async {
        for (claims, types) in [(false, false), (false, true), (true, true)] {
            let rig = WeakRig(.sockets, .threeG)
            await rig.measured()
            await rig.clock.advance(by: 10)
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

    /// Typed just before the pane was left: the question that began then, with no fence, is no answer for the return.
    func testAReturnFencesAPaneWhoseTypingWentUnanswered() async {
        for away in [1.0, 4] {
            let rig = WeakRig(.sockets, .threeG)
            await rig.measured()
            await rig.clock.advance(by: 20)
            swallow(rig)
            rig.pane.stream.send(text: "a")
            await rig.clock.advance(by: away)
            comeBack(rig)
            rig.pane.stream.send(text: "\r")
            await rig.clock.advance(by: 1)
            XCTAssertEqual(typed(rig), ["a"], "\(away)")
            XCTAssertFalse(rig.pane.stream.isCurrent, "\(away)")
            await rig.stop()
        }
    }

    /// The control connection answers after the background before the pane comes on show: that is no sign of the
    /// pane's own socket.
    func testTheControlConnectionsAnswerIsNoSignOfAWarmPanesSocket() async {
        let rig = await dead()
        await rig.clock.advance(by: 20)
        rig.control.enteredBackground()
        await rig.clock.advance(by: 5)
        rig.control.wake()
        await rig.clock.advance(by: 3)
        comeBack(rig)
        rig.pane.stream.send(text: "a")
        await rig.clock.advance(by: 1)
        XCTAssertEqual(typed(rig), [])
        XCTAssertFalse(rig.pane.stream.isCurrent)
        await rig.stop()
    }

    /// The sink has more than it can hold as the pane comes back: its socket is asked once reading goes on.
    func testAWarmPaneThatIsNotReadIsAskedOnceItIs() async {
        let rig = await dead()
        rig.pane.stream.pauseReading()
        await rig.clock.advance(by: 20)
        let pings = rig.sockets(of: rig.pane)[0].pings.count
        comeBack(rig)
        await rig.clock.advance(by: 1)
        XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.count, pings, "no pong could come")
        rig.pane.stream.resumeReading()
        rig.pane.stream.send(text: "a")
        await rig.clock.advance(by: 1)
        XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.count, pings + 1)
        XCTAssertEqual(typed(rig), [])
        await rig.stop()
    }

    /// The pong of one return says that the socket lives: the next one, a second later, asks nothing.
    func testAPongIsASignOfLifeForTheNextReturn() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.measured()
        await rig.clock.advance(by: 20)
        comeBack(rig)
        await rig.clock.advance(by: 1)
        let pings = rig.sockets(of: rig.pane)[0].pings.count
        comeBack(rig)
        XCTAssertTrue(rig.pane.stream.isCurrent)
        await rig.clock.advance(by: 1)
        XCTAssertEqual(rig.sockets(of: rig.pane)[0].pings.count, pings)
        await rig.stop()
    }

    /// The size was claimed anew, and that was answered before the pong: the program's redraw is still to come.
    func testThePongOfAReturnDoesNotGoPastARedraw() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.measured()
        Task { _ = try? await rig.control.call("session.own_block", ["session_id": "session:1", "block_ids": ["block:1"], "mode": "take"]) }
        await rig.clock.advance(by: 20)
        let s = rig.pane.stream
        s.returnedWarm()
        s.returned()
        s.setClaimPending(true)
        s.send(text: "k")
        rig.server.resize(cols: 60, in: "block:1")
        await rig.clock.advance(by: 0.1)
        s.resizedBehindFence(cols: 60, rows: 24)
        s.setClaimPending(false)
        await rig.clock.advance(by: 0.3)
        XCTAssertEqual(typed(rig), [], "the redraw has not begun")
        XCTAssertTrue(s.awaitsRedraw)
        await rig.clock.advance(by: 2)
        XCTAssertEqual(typed(rig), ["k"], "none came")
        await rig.stop()
    }

    func testAWarmPaneThatJustHeardSomethingIsNotAsked() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.measured()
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

    /// What was on its way counts as sent, so the RESUME is refused and the history comes anew.
    func testAHistoryThatFellSilentIsLoadedAgain() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.measured()
        rig.server.snapshotBytes = 300_000
        rig.pane.stream.restart()
        await rig.until(20) { rig.pane.snapshotsBegun == 2 }
        rig.sockets(of: rig.pane)[1].flow.down.isStuck = true
        let t0 = rig.time
        await rig.until(120) { rig.sockets(of: rig.pane)[1].isOver }
        XCTAssertEqual(rig.time - t0, 30, accuracy: 1)
        await rig.until(30) { rig.pane.snapshotEnds.count == 2 }
        XCTAssertEqual(rig.pane.snapshotEnds.count, 2)
        XCTAssertEqual(rig.server.refusals, [0x03])
        await rig.stop()
    }

    /// Histories at 8 KB/s, in messages that take 8 s each, and 32 s where four panes load at once. Cutting one
    /// would begin it anew, for ever.
    func testASlowHistoryIsNeverCut() async {
        for panes in [1, 2, 4] {
            let rig = WeakRig(.sockets, .weak)
            await rig.measured(panes: panes)
            rig.server.snapshotBytes = 200_000
            for p in rig.panes { p.stream.restart() }
            await rig.until(300, step: 1) { rig.panes.allSatisfy { $0.snapshotEnds.count == 2 } }
            XCTAssertEqual(rig.server.refusals, [], "\(panes) panes")
            await rig.until(20) { rig.panes.allSatisfy { $0.stream.isCurrent } }
            for p in rig.panes {
                XCTAssertEqual(p.snapshotEnds.count, 2, "\(panes) panes")
                XCTAssertEqual(rig.sockets(of: p).count, 2, "\(panes) panes")
                XCTAssertEqual(rig.sockets(of: p)[1].pings.filter { $0.sent < p.snapshotEnds[1] }.count, 0, "nobody asks a pane that loads")
                XCTAssertEqual(p.watchWaits, 0, "no wait is left")
            }
            await rig.stop()
        }
    }

    func testAHistoryThatIsNotReadIsNotSilent() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.measured()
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
        await rig.measured()
        rig.server.snapshotBytes = 300_000
        rig.pane.stream.restart()
        await rig.until(20) { rig.pane.snapshotsBegun == 2 }
        rig.link.isOut = true
        rig.control.enteredBackground()
        await rig.clock.advance(by: 0.1)
        XCTAssertEqual(rig.pane.watchWaits, 0)
        await rig.clock.advance(by: 50)
        XCTAssertEqual(rig.sockets(of: rig.pane).count, 2)
        await rig.stop()
    }

    /// The engine takes in the last of its backlog after the app left: reading goes on, and nothing waits.
    func testReadingThatGoesOnInTheBackgroundBeginsNoWatch() async {
        let rig = WeakRig(.sockets, .threeG)
        await rig.measured()
        rig.server.snapshotBytes = 300_000
        rig.pane.stream.restart()
        await rig.until(20) { rig.pane.snapshotsBegun == 2 }
        rig.pane.stream.pauseReading()
        rig.link.isOut = true
        rig.control.enteredBackground()
        rig.pane.stream.resumeReading()
        await rig.clock.advance(by: 0.1)
        XCTAssertEqual(rig.pane.watchWaits, 0)
        await rig.clock.advance(by: 100)
        XCTAssertFalse(rig.sockets(of: rig.pane)[1].isOver)
        await rig.stop()
    }
}
