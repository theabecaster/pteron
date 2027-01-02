import XCTest
@testable import RexKit

/// Typed input and key-bound actions: one queue, in order, each sent at most once after it left.
@MainActor
final class StreamInputTests: XCTestCase {
    typealias Sink = StreamSnapshotHandoffTests.Sink
    private static let write = "com.superlogical.terminal.write"

    private var notices: [TerminalStream.Notice] = []
    private var streams: [TerminalStream] = []

    private func stream(_ link: FakeLink) -> (TerminalStream, SleepLog) {
        let (s, log) = makeStream(link: link, sink: Sink())
        s.onActionFailed = { [weak self] in self?.notices.append($0) }
        streams.append(s)
        return (s, log)
    }

    /// A yes or no that a test changes after a closure has it.
    @MainActor
    private final class Flag {
        var on = true
    }

    private func action(_ s: TerminalStream, _ name: String = "pane.clear") {
        s.perform(action: name, args: nil) { _ in }
    }

    func testTextTypedDuringAWriteGoesOutTogetherAfterIt() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "a")
        s.send(text: "b")
        s.send(text: "c")
        _ = await eventually { link.waitingCount == 1 }
        XCTAssertEqual(link.written, ["a"])
        link.release()
        _ = await eventually { link.written.count == 2 }
        XCTAssertEqual(link.written, ["a", "bc"])
    }

    func testThenAloneIsAWriteOfItsOwnAfterTheFirstWasAnswered() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        // Compose's message and its Return, sent while a key's write is out, and a key after.
        XCTAssertTrue(s.send(Array("message".utf8), thenAlone: [0x0d]))
        s.send(text: "x")
        var expected = ["a"]
        for next in ["message", "\r", "x"] {
            await settle()
            XCTAssertEqual(link.written, expected, "one write at a time, never joined with the Return")
            link.release()
            expected.append(next)
            let sent = await eventually { link.written.count == expected.count }
            XCTAssertTrue(sent)
        }
        XCTAssertEqual(link.written, ["a", "message", "\r", "x"])
        link.release()
        XCTAssertEqual(notices, [])
    }

    /// What became of a message is told once: compose puts it back when it never left.
    func testThenAloneSaysOnceWhatBecameOfIt() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        var ends: [TerminalStream.Delivery] = []
        link.held = [Self.write]
        s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
        _ = await eventually { link.waitingCount == 1 }
        link.release()
        _ = await eventually { link.written.count == 2 && link.waitingCount == 1 }
        XCTAssertEqual(ends, [], "the Return is still out")
        link.release()
        let delivered = await eventually { ends == [.delivered] }
        XCTAssertTrue(delivered)
        // Still waiting behind another write as the pane leaves the screen.
        s.send(text: "a")
        s.send(Array("later".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
        s.stop()
        XCTAssertEqual(ends, [.delivered, .unsent])
        // A stopped stream takes nothing, and says so.
        XCTAssertFalse(s.send(Array("gone".utf8), thenAlone: [0x0d], ended: { ends.append($0) }))
        XCTAssertEqual(ends, [.delivered, .unsent, .unsent])
        _ = await eventually { link.waitingCount == 1 }
        link.release()
        await settle()
        XCTAssertEqual(link.written, ["message", "\r", "a"])
        XCTAssertEqual(ends.count, 3)
    }

    /// A Return whose message was refused would answer whatever the program shows.
    func testAReturnDoesNotGoWhereItsMessageWasRefused() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        var ends: [TerminalStream.Delivery] = []
        link.failures[Self.write] = [RexError(code: "not_found", message: "")]
        s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
        let told = await eventually { ends == [.refused] }
        XCTAssertTrue(told)
        await settle()
        XCTAssertEqual(link.written, ["message"])
    }

    /// The connection breaks after a piece left and before its answer: nobody knows, so nothing
    /// more goes and nothing is offered again, whichever piece it was.
    func testAMessageWhoseAnswerWasLostIsUnknown() async {
        for answered in 0...1 {
            let link = FakeLink()
            let (s, _) = stream(link)
            var ends: [TerminalStream.Delivery] = []
            link.held = [Self.write]
            s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
            for _ in 0..<answered {
                _ = await eventually { link.waitingCount == 1 }
                link.release()
            }
            _ = await eventually { link.written.count == answered + 1 && link.waitingCount == 1 }
            s.send(text: "x")
            link.held = []
            link.disconnect()
            let told = await eventually { ends == [.unknown] }
            XCTAssertTrue(told, "\(answered) answered: \(ends)")
            link.connect()
            await settle()
            XCTAssertEqual(link.written, answered == 0 ? ["message"] : ["message", "\r"])
            XCTAssertEqual(ends, [.unknown])
            XCTAssertEqual(notices, [], "the message's sender says it, once")
        }
    }

    /// A message longer than one write is one message: whichever piece is refused, nothing
    /// further of it goes, nor what was typed behind it.
    func testNothingOfALongMessageGoesAfterARefusedPiece() async {
        for arrived in 0...2 {
            let link = FakeLink()
            link.maxMessageBytes = 1024
            let (s, _) = stream(link)
            let text = String(repeating: "m", count: s.writeBudget * 2 + 10)
            var ends: [TerminalStream.Delivery] = []
            link.held = [Self.write]
            s.send(Array(text.utf8), thenAlone: [0x0d], ended: { ends.append($0) })
            s.send(text: "x")
            for _ in 0..<arrived {
                _ = await eventually { link.waitingCount == 1 }
                XCTAssertEqual(ends, [])
                link.release()
            }
            _ = await eventually { link.written.count == arrived + 1 && link.waitingCount == 1 }
            link.fail(RexError(code: "not_found", message: ""))
            let told = await eventually { ends == [arrived == 0 ? .refused : .partial] }
            XCTAssertTrue(told, "\(arrived) arrived: \(ends)")
            await settle()
            XCTAssertEqual(link.written.count, arrived + 1, "the pieces that arrived and the refused one")
            XCTAssertFalse(link.written.contains { $0 == "x" || $0 == "\r" })
        }
    }

    /// The pane leaves the screen while a piece is out: that piece's answer says what became of
    /// the message, whose rest was dropped.
    func testAMessageStoppedOnItsWayWaitsForThePieceThatIsOut() async {
        for (failure, end) in [(nil, .partial), (RexError(code: "not_found", message: ""), .refused),
                               (RexError.local("connection lost"), .unknown), (RexError.unsent("not connected"), .unsent)]
            as [(RexError?, TerminalStream.Delivery)] {
            let link = FakeLink()
            let (s, _) = stream(link)
            var ends: [TerminalStream.Delivery] = []
            link.held = [Self.write]
            s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
            _ = await eventually { link.waitingCount == 1 }
            s.stop()
            XCTAssertEqual(ends, [], "not known yet")
            if let failure { link.fail(failure) } else { link.release() }
            let told = await eventually { ends == [end] }
            XCTAssertTrue(told, "\(end): \(ends)")
            XCTAssertEqual(link.written, ["message"])
        }
    }

    /// Nothing of a message is sent again by itself: a piece that never left ends it, and what
    /// was typed behind it goes with it.
    func testAPieceThatNeverLeftEndsItsMessage() async {
        for arrived in 0...1 {
            let link = FakeLink()
            let (s, _) = stream(link)
            var ends: [TerminalStream.Delivery] = [], dropped = 0
            s.onInputDropped = { dropped += 1 }
            link.held = [Self.write]
            if arrived == 0 { link.failures[Self.write] = [RexError.unsent("not connected")] }
            s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
            s.send(text: "x\r")
            if arrived == 1 {
                _ = await eventually { link.waitingCount == 1 }
                link.failures[Self.write] = [RexError.unsent("not connected")]
                link.release()
            }
            link.held = []
            let told = await eventually { !ends.isEmpty && !s.hasPendingInput }
            XCTAssertTrue(told, "\(ends) \(link.written)")
            await settle()
            XCTAssertEqual(ends, [arrived == 0 ? .unsent : .partial])
            XCTAssertEqual(link.written, arrived == 0 ? [] : ["message"])
            XCTAssertGreaterThan(dropped, 0)
            // Typed after it was told: it goes.
            s.send(text: "y")
            XCTAssertEqual(link.written.last, "y")
        }
    }

    /// The fence goes up in the turn after a message's text was answered. The Return was with
    /// the socket before that, or it never goes.
    func testAReturnNeverLeavesBehindAFenceThatWentUpAfterItsTurn() async {
        for startsNow in [true, false] {
            let link = FakeLink()
            link.startsNow = startsNow
            let (s, _) = stream(link)
            var ends: [TerminalStream.Delivery] = []
            var writtenAtFence: [String]?
            link.held = [Self.write]
            s.send(Array("message".utf8), thenAlone: [0x0d], still: {
                // Asked for the Return: this runs before any task its turn starts.
                if link.written == ["message"], writtenAtFence == nil {
                    Task {
                        writtenAtFence = link.written
                        s.restart()
                    }
                }
                return true
            }, ended: { ends.append($0) })
            _ = await eventually { link.waitingCount == 1 }
            link.held = []
            link.release()
            let told = await eventually { ends.count == 1 && writtenAtFence != nil }
            XCTAssertTrue(told, "\(ends)")
            await settle()
            XCTAssertEqual(link.written, writtenAtFence, "nothing left behind the fence")
            XCTAssertEqual(ends, [startsNow ? .delivered : .partial])
        }
    }

    /// A second message is being saved while the first one's Return is refused: it was meant for a
    /// line without the first one's text, so its stamp is an old one, though the connection stayed.
    func testInputThatArrivedInPartOutdatesTheStamp() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        var ends: [TerminalStream.Delivery] = []
        link.held = [Self.write]
        s.send(Array("message".utf8), thenAlone: [0x0d], ended: { ends.append($0) })
        _ = await eventually { link.waitingCount == 1 }
        link.release()
        _ = await eventually { link.written.count == 2 && link.waitingCount == 1 }
        let stamp = s.inputStamp, typed = s.control.inputActivity.typed(in: s.blockID)
        // An action picked behind it doesn't run, and hears that.
        var ran: [Bool] = []
        s.perform(action: "dev_layout", args: nil, origin: .palette, title: "Dev Layout", ended: { ran.append($0) }) { _ in }
        link.fail(RexError(code: "not_found", message: ""))
        let told = await eventually { ends == [.partial] }
        XCTAssertTrue(told, "\(ends)")
        XCTAssertEqual(ran, [false])
        // The action counted once: the loss does too, for who read the pane before it.
        XCTAssertEqual(s.control.inputActivity.typed(in: s.blockID), typed + 2)
        XCTAssertNotEqual(s.inputStamp, stamp)
        XCTAssertFalse(s.inputStamp.isSameBehindFence(as: stamp))
        XCTAssertTrue(s.inputStamp.lostInput(since: stamp))
    }

    /// The pane leaves the screen with a message half sent. Whoever read it before (the watch) sees that
    /// its line is another by now, though the stream is gone; before anyone is told how it ended.
    func testInputDroppedAsAPaneLeavesCountsAsTyped() async {
        let ways: [(TerminalStream) -> Void] = [{ $0.park() }, { $0.stop() }, { $0.moved(to: "session:other") }]
        for leave in ways {
            let link = FakeLink()
            let (s, _) = stream(link)
            let activity = s.control.inputActivity
            var ends: [TerminalStream.Delivery] = [], atEnd: [Int] = []
            link.held = [Self.write]
            s.send(Array("message".utf8), thenAlone: [0x0d], ended: {
                ends.append($0)
                atEnd.append(activity.typed(in: s.blockID))
            })
            _ = await eventually { link.waitingCount == 1 }
            let typed = activity.typed(in: s.blockID)
            leave(s)
            XCTAssertGreaterThan(activity.typed(in: s.blockID), typed)
            link.held = []
            link.release()
            let told = await eventually { ends == [.partial] }
            XCTAssertTrue(told, "\(ends)")
            XCTAssertGreaterThan(atEnd.first ?? 0, typed)
            XCTAssertEqual(link.written, ["message"])
        }
    }

    /// A focus report that a leaving pane drops is no input lost, and neither is typing that arrived.
    func testAPaneThatLeavesWithNothingTypedOnItsWayCountsNothing() async {
        for report in ["\u{1b}[I", "\u{1b}[O"] {
            for behind in [true, false] {
                let link = FakeLink()
                let (s, _) = stream(link)
                s.send(text: "ls")
                let arrived = await eventually { !s.hasPendingInput }
                XCTAssertTrue(arrived)
                link.held = [Self.write]
                if behind {
                    s.send(report: Array("\u{1b}[I".utf8), left: {})
                    _ = await eventually { link.waitingCount == 1 }
                }
                if report.hasSuffix("I") { s.send(report: Array(report.utf8), left: {}) } else { s.send(report: Array(report.utf8)) }
                _ = await eventually { link.waitingCount == 1 }
                let typed = s.control.inputActivity.typed(in: s.blockID), stamp = s.inputStamp
                s.park()
                XCTAssertEqual(s.control.inputActivity.typed(in: s.blockID), typed)
                XCTAssertFalse(s.inputStamp.lostInput(since: stamp))
                link.held = []
                link.release()
            }
        }
    }

    /// A paste that was asked about is a message without a Return: asked for as it leaves, and told.
    func testAMessageWithoutAReturnIsOneWrite() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        var ends: [TerminalStream.Delivery] = []
        s.send(Array("a\rb".utf8), thenAlone: [], still: { true }, ended: { ends.append($0) })
        s.send(Array("no".utf8), thenAlone: [], still: { false }, ended: { ends.append($0) })
        s.send([], thenAlone: [], ended: { ends.append($0) })
        let told = await eventually { ends.count == 3 }
        XCTAssertTrue(told)
        XCTAssertEqual(ends, [.unsent, .delivered, .unsent])
        XCTAssertEqual(link.written, ["a\rb"])
    }

    /// The connection drops and returns between the text's answer and the Return: it was meant for
    /// the screen before that (`InputStamp`).
    func testAReturnNeverCrossesALostConnection() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        var ends: [TerminalStream.Delivery] = []
        let stamp = s.inputStamp
        link.held = [Self.write]
        s.send(Array("message".utf8), thenAlone: [0x0d], still: { s.inputStamp == stamp }, ended: { ends.append($0) })
        _ = await eventually { link.waitingCount == 1 }
        link.held = []
        link.release()
        link.disconnect()
        await settle()
        XCTAssertEqual(ends, [], "the Return waits for a connection")
        link.connect()
        let told = await eventually { !ends.isEmpty }
        XCTAssertTrue(told)
        XCTAssertEqual(ends, [.partial])
        XCTAssertEqual(link.written, ["message"])
    }

    /// The pane's tab moves in the turn after a key's, which hasn't left yet: it goes nowhere.
    func testAWriteThatWaitsForItsTaskDoesNotOutliveAMove() async {
        let link = FakeLink()
        link.startsNow = false
        let (s, _) = stream(link)
        s.send(text: "a")
        var lost = 0
        s.onInputDropped = { lost += 1 }
        s.moved(to: "session:other")
        XCTAssertEqual(lost, 1)
        await catchUp(s, link)
        await settle()
        XCTAssertEqual(link.written, [])
    }

    /// Asked as its turn comes, not as it was queued: a message nobody wants sent any more goes
    /// whole, unsent, and what was typed behind it goes with it: a Return there would run what
    /// stood in the line before the message.
    func testAMessageThatIsNoLongerWantedNeverLeaves() async {
        let link = FakeLink()
        link.maxMessageBytes = 1024
        let (s, _) = stream(link)
        var ends: [TerminalStream.Delivery] = []
        let wanted = Flag()
        link.held = [Self.write]
        s.send(text: "a")
        s.send([UInt8](repeating: 0x6d, count: s.writeBudget * 2), thenAlone: [0x0d], still: { wanted.on },
               ended: { ends.append($0) })
        s.send(text: "\r")
        _ = await eventually { link.waitingCount == 1 }
        XCTAssertEqual(ends, [], "it was wanted as it was queued")
        let stamp = s.inputStamp
        wanted.on = false
        link.held = []
        link.release()
        let told = await eventually { ends == [.unsent] }
        XCTAssertTrue(told, "\(ends)")
        await settle()
        XCTAssertEqual(link.written, ["a"])
        XCTAssertTrue(s.inputStamp.lostInput(since: stamp))
        // Not wanted once a piece arrived: the Return stays here.
        wanted.on = true
        link.held = [Self.write]
        s.send(Array("message".utf8), thenAlone: [0x0d], still: { wanted.on }, ended: { ends.append($0) })
        _ = await eventually { link.waitingCount == 1 }
        wanted.on = false
        link.held = []
        link.release()
        let partly = await eventually { ends == [.unsent, .partial] }
        XCTAssertTrue(partly, "\(ends)")
        XCTAssertEqual(link.written, ["a", "message"])
        XCTAssertFalse(s.hasPendingInput)
    }

    /// The server takes none of a message: the Return typed behind it stays here too.
    func testWhatWasTypedBehindARefusedMessageGoesWithIt() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        var ends: [TerminalStream.Delivery] = []
        link.held = [Self.write]
        s.send(Array("message".utf8), thenAlone: [], ended: { ends.append($0) })
        s.send(text: "\r")
        _ = await eventually { link.waitingCount == 1 }
        let stamp = s.inputStamp
        link.held = []
        link.fail(RexError(code: "invalid", message: ""))
        let told = await eventually { ends == [.refused] }
        XCTAssertTrue(told, "\(ends)")
        await settle()
        XCTAssertEqual(link.written, ["message"])
        XCTAssertFalse(s.hasPendingInput)
        XCTAssertTrue(s.inputStamp.lostInput(since: stamp))
    }

    func testTextActionTextKeepTheirOrderWithAWriteInFlight() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write, "client.action", "client.key"]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        // All of this is asked for while the first write is out.
        s.send(text: "b")
        action(s)
        s.send(text: "c")
        s.forward(key: ["key": "F5"])
        s.send(text: "d")
        s.send(text: "e")
        var expected = ["w:a"]
        for next in ["w:b", "client.action", "w:c", "client.key", "w:de"] {
            await settle()
            XCTAssertEqual(link.inputTrace, expected, "nothing overtakes the request that is out")
            link.release()
            expected.append(next)
            let sent = await eventually { link.inputTrace.count == expected.count && link.waitingCount == 1 }
            XCTAssertTrue(sent)
        }
        XCTAssertEqual(link.inputTrace, ["w:a", "w:b", "client.action", "w:c", "client.key", "w:de"])
        link.release()
        XCTAssertEqual(notices, [])
    }

    func testTextActionTextWaitOfflineAndGoOutInOrder() async {
        let link = FakeLink(connected: false)
        let (s, _) = stream(link)
        s.send(text: "a")
        action(s)
        s.send(text: "b")
        s.forward(key: ["key": "F5"])
        await settle()
        XCTAssertEqual(link.calls.count, 0, "nothing is tried, and nothing is lost, without a connection")
        XCTAssertEqual(notices, [])
        link.connect()
        _ = await eventually { link.inputTrace.count == 4 }
        XCTAssertEqual(link.inputTrace, ["w:a", "client.action", "w:b", "client.key"])
        XCTAssertEqual(notices, [])
    }

    func testAnActionThatNeverLeftRunsWhenTheConnectionReturns() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.failures["client.action"] = [RexError.unsent("not connected")]
        var ran = 0
        s.perform(action: "pane.clear", args: nil) { _ in ran += 1 }
        s.send(text: "x")
        _ = await eventually { link.inputTrace == ["client.action", "w:x"] }
        XCTAssertEqual(link.inputTrace, ["client.action", "w:x"])
        XCTAssertEqual(ran, 1)
        XCTAssertEqual(notices, [])
    }

    func testWriteThatNeverLeftIsSentAgainExactlyOnce() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        // The socket refuses the message: the server never saw it.
        link.failures[Self.write] = [RexError.unsent("socket is not connected")]
        s.send(text: "rm x\r")
        s.send(text: "ls\r")
        _ = await eventually { !link.written.isEmpty }
        await settle()
        XCTAssertEqual(link.written.joined(), "rm x\rls\r")
        XCTAssertEqual(notices, [])
    }

    func testWriteWhoseAnswerWasLostIsNotSentAgain() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "rm x\r")
        _ = await eventually { link.waitingCount == 1 }
        // Typed behind it, on the assumption that it arrived.
        s.send(text: "ls\r")
        action(s)
        // The request is out, and the connection breaks before the answer.
        link.held = []
        link.disconnect()
        _ = await eventually { !self.notices.isEmpty }
        XCTAssertEqual(notices, [.inputLost])
        link.connect()
        await settle()
        XCTAssertEqual(link.inputTrace, ["w:rm x\r"], "the server may have run it: it must not run twice")
        // What is typed from here on goes out as usual.
        s.send(text: "y")
        _ = await eventually { link.written.count == 2 }
        XCTAssertEqual(link.inputTrace, ["w:rm x\r", "w:y"])
        XCTAssertEqual(notices.count, 1)
    }

    func testActionWhoseAnswerWasLostIsNotRunAgain() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = ["client.action"]
        action(s, "dev_layout")
        s.send(text: "x")
        _ = await eventually { link.waitingCount == 1 }
        link.held = []
        link.disconnect()
        _ = await eventually { !self.notices.isEmpty }
        XCTAssertEqual(notices, [.actionLost(action: "dev_layout", title: nil)])
        link.connect()
        await settle()
        XCTAssertEqual(link.inputTrace, ["client.action"])
    }

    func testWriteTheServerRefusedIsDroppedAndTheNextGoesOn() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.failures[Self.write] = [RexError(code: "not_found", message: "block not found", status: 404)]
        link.held = [Self.write]
        s.send(text: "a")
        s.send(text: "b")
        _ = await eventually { link.waitingCount == 1 }
        XCTAssertEqual(link.written, ["a", "b"])
        XCTAssertEqual(notices, [])
        link.release()
    }

    func testRefusedActionTellsTheUser() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.failures["client.action"] = [RexError(code: "not_found", message: "no such action", status: 404)]
        action(s, "nope")
        s.send(text: "a")
        _ = await eventually { link.written == ["a"] }
        XCTAssertEqual(notices, [.actionRefused(action: "nope", title: nil, code: "not_found")])
    }

    func testSlowActionHoldsTypingOnlySoLong() async {
        let link = FakeLink()
        let (s, log) = stream(link)
        s.actionHold = .milliseconds(20)
        log.real = [.milliseconds(20)]
        link.held = ["client.action"]
        action(s)
        s.send(text: "a")
        await Task.yield()
        XCTAssertEqual(link.inputTrace, ["client.action"])
        let typed = await eventually { link.written == ["a"] }
        XCTAssertTrue(typed)
        XCTAssertEqual(link.waitingCount, 1, "the action is still running")
        link.release()
        await settle()
        XCTAssertEqual(link.inputTrace, ["client.action", "w:a"])
    }

    // MARK: stop() and restart()

    func testStopDropsQueuedInput() async {
        let link = FakeLink(connected: false)
        let (s, _) = stream(link)
        s.start()
        s.send(text: "typed offline")
        action(s)
        s.stop()
        XCTAssertFalse(s.send(text: "typed into a closed pane"))
        link.connect()
        await settle()
        XCTAssertEqual(link.calls.count, 0)
        // Opened again later: only what is typed now goes out.
        s.start()
        _ = await eventually { link.count("data.connect") == 1 }
        await catchUp(s, link)
        XCTAssertTrue(s.send(text: "x"))
        _ = await eventually { !link.written.isEmpty }
        await settle()
        XCTAssertEqual(link.inputTrace, ["w:x"])
    }

    func testStopDuringAWriteKeepsNothingOfIt() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        s.send(text: "b")
        s.stop()
        link.held = []
        // The write that was out fails as never sent: after `stop()` it is not queued again.
        link.disconnect()
        link.connect()
        s.start()
        await catchUp(s, link)
        s.send(text: "c")
        _ = await eventually { link.written.count == 2 }
        await settle()
        XCTAssertEqual(link.written, ["a", "c"])
        XCTAssertEqual(notices, [])
    }

    func testRestartDropsQueuedInputWithItsNewSnapshot() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        s.start()
        await catchUp(s, link)
        // Typed at a current screen, with no connection to send it on.
        link.disconnect()
        s.send(text: "a")
        s.restart()
        link.connect()
        _ = await eventually { link.sockets.count == 2 }
        // The fresh stream's snapshot replaces the screen "a" was typed at.
        await catchUp(s, link)
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(notices, [.paneChanged])
    }

    // MARK: Bytes

    func testOnlyValidUTF8IsSent() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        XCTAssertTrue(s.send(text: "é"))
        _ = await eventually { link.waitingCount == 1 }
        // An X10 mouse report at column 129: the column byte, 0xA1, is not UTF-8. Typed loosely
        // it would arrive as U+FFFD, three other bytes.
        XCTAssertFalse(s.send([0x1b, 0x5b, 0x4d, 0x20, 0xA1, 0x21]))
        // The same click as an SGR report, and as a UTF-8 (1005) report, are plain UTF-8.
        XCTAssertTrue(s.send(Array("\u{1b}[<0;129;1M".utf8)))
        XCTAssertTrue(s.send([0x1b, 0x5b, 0x4d, 0x20, 0xC2, 0xA1, 0x21]))
        XCTAssertTrue(s.send([]))
        link.release()
        _ = await eventually { link.written.count == 2 }
        XCTAssertEqual(link.written, ["é", "\u{1b}[<0;129;1M\u{1b}[M \u{a1}!"])
        XCTAssertEqual(link.written.joined().unicodeScalars.contains("\u{fffd}"), false)
        link.release()
    }

    // MARK: Pending input, for a long read on the same connection

    func testPendingInputCoversAWriteInFlightAndWhatWaitsBehindIt() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        let activity = s.control.inputActivity
        XCTAssertFalse(s.hasPendingInput)
        XCTAssertFalse(activity.busy)
        link.held = [Self.write]
        s.send(text: "a")
        s.send(text: "b")
        XCTAssertTrue(s.hasPendingInput)
        XCTAssertTrue(activity.busy)
        var idle = false
        let waiter = Task { @MainActor in
            await activity.idle()
            idle = true
        }
        _ = await eventually { link.waitingCount == 1 }
        link.release()
        _ = await eventually { link.waitingCount == 1 }
        await settle()
        XCTAssertFalse(idle, "the queued write is still on its way")
        XCTAssertTrue(s.hasPendingInput)
        link.release()
        _ = await eventually { idle }
        await waiter.value
        XCTAssertTrue(idle)
        XCTAssertFalse(s.hasPendingInput)
        XCTAssertFalse(activity.busy)
    }

    func testIdleReturnsAtOnceWithNothingOnItsWayAndOnCancel() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        await s.control.inputActivity.idle()
        link.held = [Self.write]
        s.send(text: "a")
        let waiter = Task { @MainActor in await s.control.inputActivity.idle() }
        await settle()
        waiter.cancel()
        await waiter.value
        XCTAssertTrue(s.hasPendingInput, "a cancelled wait changes nothing")
        link.release()
    }

    /// A reply waits for what was typed in its pane, a limited time, and not for another pane's.
    func testSettleWaitsForThePanesInputUpToItsLimit() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        let activity = s.control.inputActivity
        link.held = [Self.write]
        s.send(text: "a")
        XCTAssertTrue(activity.busy(in: s.blockID) && !activity.busy(in: "another"))
        await activity.settle("another", within: .seconds(60))
        await activity.settle(s.blockID, within: .milliseconds(20))
        XCTAssertTrue(activity.busy(in: s.blockID), "the limit ends the wait")
        let waiter = Task { @MainActor in await activity.settle(s.blockID, within: .seconds(60)) }
        _ = await eventually { link.waitingCount == 1 }
        link.release()
        await waiter.value
        XCTAssertFalse(activity.busy(in: s.blockID))
    }

    func testStopDropsQueuedInputFromPending() async {
        let link = FakeLink(connected: false)
        let (s, _) = stream(link)
        s.send(text: "a")
        XCTAssertTrue(s.control.inputActivity.busy)
        s.stop()
        XCTAssertFalse(s.hasPendingInput)
        XCTAssertFalse(s.control.inputActivity.busy)
    }

    func testIdleReturnsWhenTheConnectionDropsWithInputQueued() async {
        let activity = InputActivity()
        let stream = NSObject()
        activity.set(stream, pending: true)
        var returned = false
        let waiter = Task { @MainActor in
            await activity.idle()
            returned = true
        }
        await settle()
        XCTAssertFalse(returned, "connected, it waits for the input")
        activity.connection(false)
        _ = await eventually { returned }
        XCTAssertTrue(returned, "input waits for the next connection: the read stops now")
        await waiter.value
        XCTAssertTrue(activity.busy, "the input still counts")
        await activity.idle()  // down: at once
        activity.connection(true)
        let again = Task { @MainActor in await activity.idle() }
        await settle()
        activity.set(stream, pending: false)
        await again.value
        XCTAssertFalse(activity.busy)
    }

    /// A message that is being saved before its stream has it: others see it as typed and wait.
    func testExpectedInputCountsForItsPaneUntilItEnds() async {
        let activity = InputActivity()
        let input = activity.expect(in: "a")
        XCTAssertEqual(activity.typed(in: "a"), 1)
        XCTAssertTrue(activity.busy(in: "a"))
        XCTAssertFalse(activity.busy(in: "b"))
        XCTAssertTrue(activity.expects(in: "a"))
        XCTAssertFalse(activity.expects(in: "b"))
        let waiter = Task { @MainActor in await activity.settle("a", within: .seconds(10)) }
        await settle()
        input.end()
        await waiter.value
        XCTAssertFalse(activity.busy)
        XCTAssertFalse(activity.expects(in: "a"))
    }

    func testStopTakesAWriteInFlightOutOfPending() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(s.control.inputActivity.busy)
        s.stop()
        XCTAssertFalse(s.hasPendingInput)
        XCTAssertFalse(s.control.inputActivity.busy)
        link.release()
        await settle()
        XCTAssertFalse(s.control.inputActivity.busy)
    }

    // MARK: Picked from the palette

    private func palette(_ s: TerminalStream, _ name: String = "dev_layout", ended: (@MainActor (Bool) -> Void)? = nil) {
        s.perform(action: name, args: nil, origin: .palette, title: "Dev Layout", ended: ended) { _ in }
    }

    func testAPalettePickSaysSoAndKeepsItsPlaceBehindKeys() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        var ended: [Bool] = []
        palette(s) { ended.append($0) }
        s.send(text: "b")
        await settle()
        XCTAssertEqual(link.inputTrace, ["w:a"], "it waits behind the keys typed before it")
        link.held = []
        link.release()
        _ = await eventually { link.inputTrace.count == 3 }
        XCTAssertEqual(link.inputTrace, ["w:a", "client.action", "w:b"])
        let call = link.calls.first { $0.method == "client.action" }
        XCTAssertEqual(call?.payload.str("origin"), "palette")
        XCTAssertEqual(call?.payload.str("action"), "dev_layout")
        XCTAssertEqual(ended, [true])
        XCTAssertEqual(notices, [])
    }

    /// The palette's center lets go of a question first: the call waits for it, in its place.
    func testWhatRunsFirstHoldsTheActionAndTheKeysBehindIt() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        let gate = Flag()
        s.perform(action: "dev_layout", args: nil, origin: .palette, title: "Dev Layout", first: {
            while gate.on { try? await Task.sleep(for: .milliseconds(2)) }
        }) { _ in }
        s.send(text: "b")
        await settle()
        XCTAssertEqual(link.inputTrace, [])
        gate.on = false
        _ = await eventually { link.inputTrace.count == 2 }
        XCTAssertEqual(link.inputTrace, ["client.action", "w:b"])
    }

    /// `left` is told once the wait is over, before the server can have the call.
    func testLeftIsToldAsTheRequestLeaves() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        let gate = Flag()
        var sentBefore: [Int] = []
        s.perform(action: "dev_layout", args: nil, first: {
            while gate.on { try? await Task.sleep(for: .milliseconds(2)) }
        }, left: { sentBefore.append(link.count("client.action")) }) { _ in }
        await settle()
        XCTAssertEqual(sentBefore, [])
        gate.on = false
        _ = await eventually { link.count("client.action") == 1 }
        XCTAssertEqual(sentBefore, [0])
    }

    func testAKeyStillSaysKey() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        action(s, "dev_layout")
        _ = await eventually { link.count("client.action") == 1 }
        XCTAssertEqual(link.calls.first { $0.method == "client.action" }?.payload.str("origin"), "key")
    }

    func testAPalettePickWithoutAConnectionFailsAtOnceAndNeverRunsLater() async {
        let link = FakeLink(connected: false)
        let (s, _) = stream(link)
        var ended: [Bool] = []
        palette(s) { ended.append($0) }
        XCTAssertEqual(notices, [.actionNotSent(action: "dev_layout", title: "Dev Layout")], "at once, in the same turn")
        XCTAssertEqual(ended, [false])
        link.connect()
        await settle()
        XCTAssertEqual(link.count("client.action"), 0)
    }

    func testAPalettePickThatNeverLeftIsDroppedNotQueued() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.failures["client.action"] = [RexError.unsent("not connected")]
        var ended: [Bool] = []
        palette(s) { ended.append($0) }
        s.send(text: "x")
        _ = await eventually { link.written == ["x"] }
        await settle()
        XCTAssertEqual(link.inputTrace, ["w:x"], "never sent later")
        XCTAssertEqual(notices, [.actionNotSent(action: "dev_layout", title: "Dev Layout")])
        XCTAssertEqual(ended, [false])
    }

    func testARefusedPalettePickNamesItsTitle() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.failures["client.action"] = [RexError(code: "not_found", message: "no such action", status: 404)]
        palette(s)
        _ = await eventually { !self.notices.isEmpty }
        XCTAssertEqual(notices, [.actionRefused(action: "dev_layout", title: "Dev Layout", code: "not_found")])
    }

    func testAPalettePickWhoseAnswerWasLostEndsQuietly() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = ["client.action"]
        var ended: [Bool] = []
        palette(s) { ended.append($0) }
        _ = await eventually { link.waitingCount == 1 }
        link.held = []
        link.disconnect()
        _ = await eventually { !ended.isEmpty }
        XCTAssertEqual(ended, [false])
        link.connect()
        await settle()
        XCTAssertEqual(link.inputTrace, ["client.action"], "never sent again")
        XCTAssertEqual(notices, [])
    }

    func testAStreamThatGoesWithoutStopTakesItsInputOut() async {
        let link = FakeLink(connected: false)
        var made: TerminalStream? = makeStream(link: link, sink: Sink()).0
        let activity = made!.control.inputActivity
        let control = made!.control
        made!.send(text: "a")
        XCTAssertTrue(activity.busy)
        var returned = false
        let waiter = Task { @MainActor in
            await activity.idle()
            returned = true
        }
        await settle()
        XCTAssertFalse(returned)
        made = nil
        _ = await eventually { returned }
        XCTAssertTrue(returned)
        XCTAssertFalse(activity.busy)
        await waiter.value
        _ = control
    }

    // MARK: Input that goes once or not at all

    func testSendOnceTypesTheTextOnceAndSaysSo() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        var ended: [TerminalStream.Delivery] = []
        s.sendOnce(text: "\r") { ended.append($0) }
        _ = await eventually { !ended.isEmpty }
        await settle()
        XCTAssertEqual(link.written, ["\r"])
        XCTAssertEqual(ended, [.delivered])
        XCTAssertEqual(notices, [])
    }

    func testSendOnceWaitsItsTurnBehindWhatWasTyped() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        var ended: [TerminalStream.Delivery] = []
        s.sendOnce(text: "\r") { ended.append($0) }
        s.send(text: "b")
        await settle()
        XCTAssertEqual(link.inputTrace, ["w:a"], "nothing overtakes the request that is out")
        for _ in 0..<3 {
            link.release()
            await settle()
        }
        XCTAssertEqual(link.inputTrace, ["w:a", "w:\r", "w:b"])
        XCTAssertEqual(ended, [.delivered])
    }

    /// Input that waits before it writes does so as the request in flight: what is typed
    /// meanwhile stays behind it, and it is asked how long only when its turn has come.
    func testSendOnceThatHoldsKeepsLaterKeysBehindIt() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        var asked = 0
        var ended: [TerminalStream.Delivery] = []
        XCTAssertTrue(s.sendOnce(text: "C", hold: { asked += 1; return .milliseconds(30) }) { ended.append($0) })
        s.send(text: "b")
        await settle()
        XCTAssertEqual(asked, 0, "not before its turn")
        for _ in 0..<3 {
            _ = await eventually { link.waitingCount == 1 }
            link.release()
        }
        _ = await eventually { link.inputTrace.count == 3 }
        XCTAssertEqual(link.inputTrace, ["w:a", "w:C", "w:b"])
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(ended, [.delivered])
    }

    /// What is typed right after an Esc stays behind it for the settle time, so the program
    /// doesn't read the two as Alt and a key.
    func testSendOnceThatSettlesKeepsLaterKeysAwayFromIt() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        var wake: CheckedContinuation<Void, Never>?
        s.sleep = { d in
            guard d == .milliseconds(50) else { try? await Task.sleep(for: d); return }
            await withCheckedContinuation { wake = $0 }
        }
        var ended: [TerminalStream.Delivery] = []
        s.sendOnce(text: "\u{1b}", settle: .milliseconds(50)) { ended.append($0) }
        s.send(text: "b")
        _ = await eventually { wake != nil }
        await settle()
        XCTAssertEqual(link.inputTrace, ["w:\u{1b}"], "still settling")
        wake?.resume()
        _ = await eventually { link.inputTrace.count == 2 }
        XCTAssertEqual(link.inputTrace, ["w:\u{1b}", "w:b"])
        XCTAssertEqual(ended, [.delivered])
    }

    /// Both are writes, and Rex doesn't order writes: a key typed behind one waits for its answer,
    /// however long that takes. Only an action gives typing its turn after `actionHold`.
    func testAKeyNeverOvertakesAnAnswerOrAReportThatIsOut() async {
        for report in [false, true] {
            let link = FakeLink()
            let (s, log) = stream(link)
            s.actionHold = .milliseconds(20)
            log.real = [.milliseconds(20)]
            link.held = [Self.write]
            if report { s.send(report: Array("C".utf8), left: {}) } else { s.sendOnce(text: "C") { _ in } }
            s.send(text: "a")
            _ = await eventually { link.waitingCount == 1 }
            try? await Task.sleep(for: .milliseconds(60))
            await settle()
            XCTAssertEqual(link.written, ["C"], "unanswered: the key waits")
            link.release()
            let sent = await eventually { link.written == ["C", "a"] }
            XCTAssertTrue(sent)
            while link.waitingCount > 0 { link.release() }
        }
    }

    func testSendOnceThatIsNoLongerWantedAtItsTurnIsDropped() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        let wanted = Flag()
        var ended: [TerminalStream.Delivery] = []
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        s.sendOnce(text: "C", still: { wanted.on }) { ended.append($0) }
        s.send(text: "b")
        wanted.on = false
        for _ in 0..<2 {
            _ = await eventually { link.waitingCount == 1 }
            link.release()
        }
        _ = await eventually { link.inputTrace.count == 2 }
        XCTAssertEqual(link.inputTrace, ["w:a", "w:b"])
        XCTAssertEqual(ended, [.unsent])
        XCTAssertEqual(notices, [])
    }

    /// A report sent as a write of its own is joined with nothing typed around it, and says
    /// when it leaves.
    func testAReportOfItsOwnIsNeverJoinedWithWhatIsTypedAroundIt() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        var left = 0
        s.send(text: "b")
        XCTAssertTrue(s.send(report: Array("\u{1b}[I".utf8)) { left += 1 })
        XCTAssertTrue(s.send(report: Array("\u{1b}[<0;1;1M".utf8)))
        s.send(text: "c")
        await settle()
        XCTAssertEqual(left, 0, "still queued")
        for _ in 0..<5 {
            _ = await eventually { link.waitingCount == 1 }
            link.release()
        }
        _ = await eventually { link.inputTrace.count == 5 }
        XCTAssertEqual(link.inputTrace, ["w:a", "w:b", "w:\u{1b}[I", "w:\u{1b}[<0;1;1M", "w:c"])
        XCTAssertEqual(left, 1)
        XCTAssertEqual(notices, [])
    }

    /// Every key, click and one-off text counts as typed in the pane; the focus the terminal
    /// reports by itself does not.
    func testAFocusReportIsNotTyping() async {
        let (s, _) = stream(FakeLink())
        let activity = s.control.inputActivity
        func count(_ send: () -> Void) -> Int {
            let before = activity.typed(in: s.blockID)
            send()
            return activity.typed(in: s.blockID) - before
        }
        for focus in ["\u{1b}[I", "\u{1b}[O"] {
            XCTAssertEqual(count { s.send(report: Array(focus.utf8)) }, 0)
            XCTAssertEqual(count { s.send(report: Array(focus.utf8), left: {}) }, 0)
        }
        XCTAssertEqual(count { s.send(report: Array("\u{1b}[<0;1;1M".utf8)) }, 1)
        XCTAssertEqual(count { s.send(report: Array("\u{1b}[<0;1;1M".utf8), left: {}) }, 1)
        XCTAssertEqual(count { s.send(text: "x") }, 1)
        XCTAssertEqual(count { s.sendOnce(text: "x") { _ in } }, 1)
    }

    func testAReportOfItsOwnIsDroppedBehindTheFence() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        s.restart()
        XCTAssertTrue(s.isFenced)
        var left = 0
        XCTAssertFalse(s.send(report: Array("\u{1b}[I".utf8)) { left += 1 })
        await settle()
        XCTAssertEqual(left, 0)
    }

    func testSendOnceWithoutAConnectionIsDroppedAndNeverSentLater() async {
        let link = FakeLink(connected: false)
        let (s, _) = stream(link)
        var ended: [TerminalStream.Delivery] = []
        s.sendOnce(text: "\r") { ended.append($0) }
        XCTAssertEqual(ended, [.unsent])
        link.connect()
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertFalse(s.hasPendingInput)
    }

    func testSendOnceThatWaitedTooLongIsDroppedNotSentLate() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        s.now = { .now }
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        var ended: [TerminalStream.Delivery] = []
        s.sendOnce(text: "\r", within: .milliseconds(20)) { ended.append($0) }
        try? await Task.sleep(for: .milliseconds(60))
        link.release()
        _ = await eventually { !ended.isEmpty }
        await settle()
        XCTAssertEqual(link.written, ["a"], "what it answered may be gone: it is not typed late")
        XCTAssertEqual(ended, [.unsent])
        XCTAssertEqual(notices, [])
    }

    func testSendOnceWhoseAnswerWasLostIsNeverSentAgain() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        var ended: [TerminalStream.Delivery] = []
        s.sendOnce(text: "\u{3}") { ended.append($0) }
        _ = await eventually { link.waitingCount == 1 }
        s.send(text: "typed behind it")
        link.disconnect()
        _ = await eventually { !ended.isEmpty }
        XCTAssertEqual(ended, [.unknown])
        link.connect()
        await settle()
        XCTAssertEqual(link.written, ["\u{3}"], "sent once, and what was typed behind it went with it")
        XCTAssertEqual(notices, [], "the phone shows nothing for an answer that came from elsewhere")
    }

    func testSendOnceRefusedByTheServerIsDropped() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.failures[Self.write] = [RexError(code: "block_not_found", message: "no such block", status: 404)]
        var ended: [TerminalStream.Delivery] = []
        s.sendOnce(text: "\r") { ended.append($0) }
        _ = await eventually { !ended.isEmpty }
        await settle()
        XCTAssertEqual(ended, [.refused])
        XCTAssertEqual(link.count(Self.write), 1)
    }

    func testStopTellsQueuedOnceInputThatItNeverLeft() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "a")
        _ = await eventually { link.waitingCount == 1 }
        var ended: [TerminalStream.Delivery] = []
        s.sendOnce(text: "\r") { ended.append($0) }
        s.stop()
        XCTAssertEqual(ended, [.unsent])
        link.release()
        await settle()
        XCTAssertEqual(link.written, ["a"])
    }

    func testTheControlFindsARunningStreamByItsBlock() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        XCTAssertNil(s.control.stream(block: s.blockID), "not before it starts")
        s.start()
        XCTAssertTrue(s.control.stream(block: s.blockID) === s)
        XCTAssertNil(s.control.stream(block: "block:other"))
        s.stop()
        XCTAssertNil(s.control.stream(block: s.blockID))
    }

    // MARK: A typed key leaves in the turn it is typed (`StreamLink.start`)

    func testTextTypedWithNothingOutIsWithTheSocketBeforeSendReturns() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "a")
        XCTAssertEqual(link.written, ["a"], "no task, no turn of the main actor between the key and its request")
        XCTAssertEqual(link.startedNow, 1)
        XCTAssertTrue(s.hasPendingInput, "in flight from before the hand-off")
        _ = await eventually { link.waitingCount == 1 }
        link.release()
        let idle = await eventually { !s.hasPendingInput }
        XCTAssertTrue(idle)
        XCTAssertEqual(link.written, ["a"])
    }

    /// A busy queue is as it was: what is typed behind a request waits for its answer, goes
    /// out in order, and nothing overtakes. The next key typed at an idle queue
    /// leaves in its own turn again.
    func testABurstBehindARequestKeepsItsOrder() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write, "client.action"]
        s.send(text: "a")
        s.send(text: "b")
        action(s)
        s.send(text: "c")
        s.send(text: "d")
        XCTAssertEqual(link.inputTrace, ["w:a"], "only the first is out")
        XCTAssertEqual(link.startedNow, 1)
        var expected = ["w:a"]
        for next in ["w:b", "client.action", "w:cd"] {
            await settle()
            XCTAssertEqual(link.inputTrace, expected, "nothing overtakes the request that is out")
            link.release()
            expected.append(next)
            let sent = await eventually { link.inputTrace.count == expected.count }
            XCTAssertTrue(sent)
        }
        XCTAssertEqual(link.inputTrace, ["w:a", "w:b", "client.action", "w:cd"])
        XCTAssertEqual(link.startedNow, 3, "text that waited leaves in the turn of the answer before it")
        link.release()
        let idle = await eventually { !s.hasPendingInput }
        XCTAssertTrue(idle)
        link.held = []
        s.send(text: "e")
        XCTAssertEqual(link.inputTrace.last, "w:e")
        XCTAssertEqual(link.startedNow, 4)
        XCTAssertEqual(notices, [])
    }

    /// A link whose `start` answers with a failure before it returns: `finished` runs inside
    /// `pump`. The request that never left is sent again once, the refused one is dropped,
    /// the lost one tells the user, and after each the queue is free for the next key.
    func testAStartThatFailsBeforeItReturnsSendsNothingTwiceAndLeavesNothingInFlight() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        s.start()
        await catchUp(s, link)
        // Never left: it stays first and goes out once, with what was typed behind it.
        link.startFailures = [RexError.unsent("socket is not connected")]
        s.send(text: "a")
        XCTAssertEqual(link.written, [], "the failed start sent nothing")
        s.send(text: "b")
        let sent = await eventually { !link.written.isEmpty && !s.hasPendingInput && s.isCurrent }
        XCTAssertTrue(sent)
        await settle()
        XCTAssertEqual(link.written.joined(), "ab")
        XCTAssertEqual(notices, [])

        // Refused: dropped, and the next key leaves at once.
        link.startFailures = [RexError(code: "not_found", message: "block not found", status: 404)]
        s.send(text: "c")
        XCTAssertFalse(s.hasPendingInput, "nothing is left in flight")
        s.send(text: "d")
        XCTAssertEqual(link.written.joined(), "abd")
        _ = await eventually { !s.hasPendingInput }
        XCTAssertEqual(notices, [])

        // The connection broke after the send: dropped, never sent again, and the user is told.
        link.startFailures = [RexError.local("connection lost")]
        s.send(text: "e")
        XCTAssertFalse(s.hasPendingInput)
        XCTAssertEqual(notices, [.inputLost])
        s.send(text: "f")
        let done = await eventually { !s.hasPendingInput }
        XCTAssertTrue(done)
        await settle()
        XCTAssertEqual(link.written.joined(), "abdf", "no request left twice")
    }

    func testALinkThatCannotStartNowSendsFromATaskAsBefore() async {
        let link = FakeLink()
        link.startsNow = false
        let (s, _) = stream(link)
        s.send(text: "a")
        s.send(text: "b")
        XCTAssertEqual(link.written, [])
        let sent = await eventually { link.written.joined() == "ab" && !s.hasPendingInput }
        XCTAssertTrue(sent)
        XCTAssertEqual(link.startedNow, 0)
    }

    /// Input that goes once runs in a task, as before, in its place: behind the key typed
    /// before it, and ahead of the key typed after it.
    func testSendOnceKeepsItsPlaceAroundKeysThatLeaveAtOnce() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        var ended: [TerminalStream.Delivery] = []
        s.sendOnce(text: "\r") { ended.append($0) }
        XCTAssertEqual(link.written, [], "its request starts in a task")
        s.send(text: "a")
        XCTAssertEqual(link.written, [], "and a key typed behind it waits for it")
        let first = await eventually { link.inputTrace == ["w:\r", "w:a"] && !s.hasPendingInput }
        XCTAssertTrue(first)
        XCTAssertEqual(ended, [.delivered])

        link.held = [Self.write]
        s.send(text: "b")
        s.sendOnce(text: "y") { ended.append($0) }
        XCTAssertEqual(link.inputTrace, ["w:\r", "w:a", "w:b"])
        for _ in 0..<2 {
            await settle()
            link.release()
        }
        let second = await eventually { ended.count == 2 }
        XCTAssertTrue(second)
        XCTAssertEqual(link.inputTrace, ["w:\r", "w:a", "w:b", "w:y"])
        XCTAssertEqual(ended, [.delivered, .delivered])
        XCTAssertEqual(link.startedNow, 2, "the keys; what goes once runs in a task")
    }

    /// The click path (`TerminalHost.engineSendClick`: `sendOnce` with a hold) with keys that
    /// leave in their own turn. A click at an idle queue is in flight while it holds, so a key
    /// typed meanwhile starts nothing and stays behind it; the click is told once that it was
    /// delivered. A click behind a key that left in its own turn still waits for its turn
    /// before it is asked how long to hold.
    func testAHeldClickKeepsKeysBehindItThoughAKeyLeavesInItsOwnTurn() async {
        let link = FakeLink()
        let (s, log) = stream(link)
        let hold = Duration.milliseconds(30)
        log.held = [hold]
        var asked = 0
        var ended: [TerminalStream.Delivery] = []
        XCTAssertTrue(s.sendOnce(text: "C", hold: { asked += 1; return hold }) { ended.append($0) })
        let holding = await eventually { asked == 1 }
        XCTAssertTrue(holding, "its turn came at once: nothing was out")
        s.send(text: "a")
        s.send(text: "b")
        await settle()
        XCTAssertEqual(link.inputTrace, [], "the click holds, and the keys typed meanwhile wait behind it")
        XCTAssertEqual(link.startedNow, 0, "a key behind a request in flight starts nothing in its own turn")
        XCTAssertEqual(ended, [])
        log.release(hold)
        let sent = await eventually { link.inputTrace.count == 2 && !s.hasPendingInput }
        XCTAssertTrue(sent)
        XCTAssertEqual(link.inputTrace, ["w:C", "w:ab"])
        XCTAssertEqual(ended, [.delivered], "told once")

        // Behind a key that left in its own turn: the click waits for that key's answer.
        link.held = [Self.write]
        s.send(text: "c")
        XCTAssertEqual(link.inputTrace.last, "w:c")
        XCTAssertEqual(link.startedNow, 2)
        XCTAssertTrue(s.sendOnce(text: "D", hold: { asked += 1; return hold }) { ended.append($0) })
        s.send(text: "e")
        await settle()
        XCTAssertEqual(asked, 1, "not asked before its turn")
        link.release()
        let turn = await eventually { asked == 2 }
        XCTAssertTrue(turn)
        await settle()
        XCTAssertEqual(link.inputTrace, ["w:C", "w:ab", "w:c"], "holding at its turn")
        log.release(hold)
        for _ in 0..<2 {
            _ = await eventually { link.waitingCount == 1 }
            link.release()
        }
        let done = await eventually { !s.hasPendingInput }
        XCTAssertTrue(done)
        XCTAssertEqual(link.inputTrace, ["w:C", "w:ab", "w:c", "w:D", "w:e"])
        XCTAssertEqual(ended, [.delivered, .delivered])
        XCTAssertEqual(link.startedNow, 3)
        XCTAssertEqual(notices, [])
    }

    // MARK: A key that left in its own turn, and what became of its request

    /// The request left in the key's turn and the connection broke before the answer: nobody
    /// knows whether the server ran it. It is not sent again, what was typed behind it goes
    /// with it, and the user is told, once, in a later turn.
    func testAKeyThatLeftInItsOwnTurnAndLostItsConnectionDropsTheQueueAndTellsTheUser() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "rm x\r")
        XCTAssertEqual(link.startedNow, 1)
        s.send(text: "ls\r")
        let out = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(out)
        link.held = []
        link.disconnect()
        XCTAssertEqual(notices, [], "the link answers from its task, not inside the loss")
        let told = await eventually { self.notices == [.inputLost] }
        XCTAssertTrue(told)
        XCTAssertFalse(s.hasPendingInput, "nothing in flight, nothing queued")
        link.connect()
        await settle()
        XCTAssertEqual(link.written, ["rm x\r"], "neither it nor what was typed behind it goes out again")

        // The same with the connection still up when the answer fails. The next key is free.
        link.failures[Self.write] = [RexError.local("connection lost")]
        s.send(text: "a")
        XCTAssertEqual(link.startedNow, 2)
        XCTAssertTrue(s.hasPendingInput, "out until the link says how it ended")
        s.send(text: "b")
        let again = await eventually { self.notices == [.inputLost, .inputLost] }
        XCTAssertTrue(again)
        XCTAssertFalse(s.hasPendingInput)
        s.send(text: "c")
        XCTAssertEqual(link.startedNow, 3, "the queue is idle again: the next key leaves in its own turn")
        let done = await eventually { !s.hasPendingInput }
        XCTAssertTrue(done)
        await settle()
        XCTAssertEqual(link.written, ["rm x\r", "a", "c"])
        XCTAssertEqual(notices, [.inputLost, .inputLost])
    }

    /// The socket did not take a request that was handed to it in the key's turn: the server
    /// never saw it. It goes out once more, with what was typed behind it, and
    /// only once, over the screen it was typed at.
    func testAKeyTheSocketRefusedInItsOwnTurnIsSentOnceMoreAndOnlyOnce() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        s.start()
        await catchUp(s, link)
        link.sockets[0].pingPlan = .held
        link.failures[Self.write] = [RexError.unsent("socket is not connected")]
        s.send(text: "a")
        XCTAssertEqual(link.startedNow, 1, "handed to the socket in the key's turn")
        XCTAssertEqual(link.written, [], "which did not take it")
        XCTAssertTrue(s.hasPendingInput, "in flight until the socket says so")
        s.send(text: "b")
        XCTAssertEqual(link.startedNow, 1, "a key behind it starts nothing")
        await settle()
        XCTAssertTrue(s.isFenced)
        XCTAssertEqual(link.written, [], "its screen is compared first")
        link.sockets[0].pong()
        let sent = await eventually { !link.written.isEmpty && !s.hasPendingInput }
        XCTAssertTrue(sent)
        await settle()
        XCTAssertEqual(link.written, ["ab"], "first again, ahead of what was typed since, in one write")
        XCTAssertEqual(link.count(Self.write), 1, "the server saw it once")
        XCTAssertEqual(link.startedNow, 2, "the second try")
        XCTAssertEqual(notices, [])
    }

    /// `stop()` with a request out that left in the key's turn. However the request ends
    /// afterwards (answered, never taken by the socket, lost with its connection), nothing is
    /// in flight, nothing is sent again and nobody is told.
    func testStopWithAKeyOutThatLeftInItsOwnTurnKeepsNothingOfIt() async {
        let ends: [(String, Error?)] = [
            ("answered", nil),
            ("never sent", RexError.unsent("socket is not connected")),
            ("lost", RexError.local("connection lost")),
        ]
        for (name, failure) in ends {
            let link = FakeLink()
            let (s, log) = stream(link)
            if let failure { link.failures[Self.write] = [failure] }
            s.send(text: "a")
            XCTAssertEqual(link.startedNow, 1, name)
            s.send(text: "b")
            s.stop()
            XCTAssertFalse(s.hasPendingInput, name)
            XCTAssertFalse(s.control.inputActivity.busy, name)
            await settle()
            XCTAssertFalse(s.hasPendingInput, name)
            XCTAssertFalse(s.control.inputActivity.busy, name)
            XCTAssertEqual(link.written, failure.map(Self.neverLeft) == true ? [] : ["a"], name)
            XCTAssertFalse(log.asked.contains(.milliseconds(250)), "\(name): no retry was asked for")
            XCTAssertEqual(notices, [], name)
        }
    }

    private static func neverLeft(_ error: Error) -> Bool { (error as? RexError)?.neverSent == true }

    /// The pane is opened again, and keys typed, before the request that was out at `stop()`
    /// has ended. The server may still be running that request, and it orders no two writes,
    /// so the new keys wait for its end and then go out once; the end itself is
    /// no answer for them. After that the queue is idle and a key leaves in its own turn.
    func testKeysTypedAfterStopAndStartWaitForTheRequestThatWasOutAndGoOnce() async {
        let link = FakeLink()
        let (s, _) = stream(link)
        link.held = [Self.write]
        s.send(text: "a")
        XCTAssertEqual(link.startedNow, 1)
        let out = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(out)
        s.stop()
        s.start()
        await catchUp(s, link)
        s.send(text: "c")
        s.send(text: "d")
        await settle()
        XCTAssertEqual(link.written, ["a"], "one request at a time: the write from before `stop()` is still out")
        XCTAssertEqual(link.startedNow, 1)
        // The answer to "a", late.
        link.release()
        let next = await eventually { link.written.count == 2 && link.waitingCount == 1 }
        XCTAssertTrue(next)
        XCTAssertEqual(link.written, ["a", "cd"])
        XCTAssertEqual(link.startedNow, 2)
        XCTAssertTrue(s.hasPendingInput, "the late answer was not the answer to the new keys")
        link.release()
        let idle = await eventually { !s.hasPendingInput }
        XCTAssertTrue(idle)
        link.held = []
        s.send(text: "e")
        XCTAssertEqual(link.written, ["a", "cd", "e"])
        XCTAssertEqual(link.startedNow, 3)
        _ = await eventually { !s.hasPendingInput }
        await settle()
        XCTAssertEqual(link.written, ["a", "cd", "e"], "nothing left twice")
        XCTAssertEqual(notices, [])
    }
}
