import XCTest
@testable import RexKit

/// A snapshot that is cut by a drop, or that the sink can't restore: the fence stays up, and
/// input waits, until the pane has a whole screen.
@MainActor
final class StreamSnapshotFaultTests: XCTestCase {
    private static let format = "com.superlogical.terminal.format"
    /// The snapshot up to and including READY: the history and FINISH are still to come.
    private static let half = Snapshots.envelope + Snapshots.record(tag: 5)
    private static let rest = Snapshots.record(tag: 6) + Wire.resize()

    @MainActor
    private final class Sink: TerminalSink {
        /// Whole snapshots taken, and screens drawn as text.
        var snapshots = 0
        var screens: [String] = []
        /// What `streamFence(true, screen:)` said, in order.
        var raisedOver: [Bool] = []
        var statuses: [TerminalStream.Status] = []
        /// What `streamShowsScreenItHeld` answers.
        var screenItHeld = false
        func streamShowsScreenItHeld() -> Bool { screenItHeld }
        /// When true, `streamWhenParsed` waits for `finishParsing()`, as behind a long restore.
        var parsesLate = false
        private var parsed: [@MainActor () -> Void] = []

        func streamReset(cols: Int, rows: Int) {}
        func streamSnapshot(_ text: String) { screens.append(text) }
        func streamGhosttySnapshot(_ part: GhosttySnapshotPart) -> Bool {
            if case .end(complete: true) = part { snapshots += 1 }
            return true
        }
        func streamFeed(_ bytes: UnsafeBufferPointer<UInt8>) {}
        func streamResized(cols: Int, rows: Int, owner: String?) {}
        func streamTheme(_ theme: JSONObject) {}
        func streamExited(code: Int?) {}
        func streamStatus(_ status: TerminalStream.Status) { statuses.append(status) }
        func streamFence(_ up: Bool, screen: Bool) { if up { raisedOver.append(screen) } }
        func streamWhenParsed(_ done: @escaping @MainActor () -> Void) {
            if parsesLate { parsed.append(done) } else { done() }
        }
        var waitingForParse: Int { parsed.count }
        /// Answers what waits so far; what is asked from now on is answered at once.
        func finishParsing() {
            parsesLate = false
            finishOldest(parsed.count)
        }
        /// Answers only the oldest `n`.
        func finishOldest(_ n: Int) {
            let due = parsed.prefix(n)
            parsed.removeFirst(n)
            for done in due { done() }
        }
    }

    private var streams: [TerminalStream] = []
    private var logs: [SleepLog] = []

    override func tearDown() async throws {
        for s in streams { s.stop() }
        streams = []
        for log in logs { log.release(.seconds(1)) }
        logs = []
    }

    private func stream(_ link: FakeLink) -> (TerminalStream, Sink) {
        let sink = Sink()
        let (s, log) = makeStream(link: link, sink: sink)
        log.held = [typedLife]
        logs.append(log)
        streams.append(s)
        link.replies["com.superlogical.terminal.size"] = ["columns": 80, "rows": 24, "owner": "client:mac"]
        link.replies[Self.format] = ["content": "text"]
        return (s, sink)
    }

    /// A stream that has the first half of its snapshot.
    private func halfway(_ link: FakeLink) async -> (TerminalStream, Sink) {
        let (s, sink) = stream(link)
        s.start()
        let live = await eventually { sink.statuses.last == .live }
        XCTAssertTrue(live)
        link.sockets[0].push(Self.half)
        await settle()
        XCTAssertTrue(s.isFenced)
        return (s, sink)
    }

    /// A cold pane's stream whose whole snapshot is with the sink and not decoded yet.
    private func restoring(_ link: FakeLink) async -> (TerminalStream, Sink) {
        let (s, sink) = stream(link)
        sink.parsesLate = true
        s.start()
        let live = await eventually { s.isLive }
        XCTAssertTrue(live)
        link.sockets[0].push(Wire.opening)
        let has = await eventually { sink.snapshots == 1 && sink.waitingForParse > 0 }
        XCTAssertTrue(has)
        XCTAssertTrue(s.isFenced)
        return (s, sink)
    }

    /// The fence's cap passes, and a key typed then does not leave.
    private func assertStaysFenced(_ s: TerminalStream, _ link: FakeLink, _ why: String, line: UInt = #line) async {
        try? await Task.sleep(for: s.fence.timing.cap + .milliseconds(100))
        await settle()
        XCTAssertTrue(s.isFenced, why, line: line)
        s.send(text: "k")
        await settle()
        XCTAssertEqual(link.written, [], why, line: line)
    }

    /// The RESUME fails with no REJECT, and the control connection is gone before the fresh
    /// start that follows can send its HELLO; then it is back.
    private func failResumeAndReconnect(_ s: TerminalStream, _ link: FakeLink) async {
        link.plans = [.fail]
        link.onOpen = { [unowned link] _ in link.disconnect() }
        link.sockets.last?.drop()
        let waits = await eventually { link.sockets.count == 2 && s.waitingForControl }
        XCTAssertTrue(waits)
        XCTAssertFalse(s.owesFirstScreen, "it had READY, and nothing has started over")
        link.onOpen = nil
        link.connect()
        let opened = await eventually { link.sockets.count == 3 && s.isLive }
        XCTAssertTrue(opened)
    }

    // MARK: A drop in the middle of a snapshot

    func testAResumeInsideASnapshotStaysFencedUntilItsEnd() async {
        let link = FakeLink()
        let (s, sink) = await halfway(link)
        link.sockets[0].drop()
        let resumed = await eventually { link.sockets.count == 2 && s.isLive }
        XCTAssertTrue(resumed)
        XCTAssertTrue(link.sockets[1].isResume)
        await assertStaysFenced(s, link, "the history is still arriving")
        link.sockets[1].push(Self.rest)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        XCTAssertEqual(sink.snapshots, 1)
        XCTAssertEqual(sink.screens, [])
    }

    func testAStartThatNeverSentItsHelloLeavesTheSnapshotToTheNextResume() async {
        let link = FakeLink()
        let (s, sink) = await halfway(link)
        await failResumeAndReconnect(s, link)
        XCTAssertEqual(link.sockets[2].resumeCount, UInt64(Self.half.count))
        await assertStaysFenced(s, link, "the history is still arriving")
        link.sockets[2].push(Self.rest)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        XCTAssertFalse(s.ghosttySnapshotFailed)
        XCTAssertEqual(sink.snapshots, 1)
        XCTAssertEqual(sink.screens, [])
    }

    /// What was on its way when a slow link's load was cut counts as sent: the server would refuse the count.
    func testALoadThatParkedOnASlowLinkStartsFreshAndAnAccidentalDropResumes() async {
        for slow in [true, false] {
            let link = FakeLink()
            let (s, _) = await halfway(link)
            s.control.measureForTesting(slow ? 0.3 : 0.02)
            link.sockets[0].drop()
            let resumed = await eventually { link.sockets.count == 2 && s.isLive }
            XCTAssertTrue(resumed)
            XCTAssertTrue(link.sockets[1].isResume, "slow: \(slow)")
            XCTAssertTrue(s.loadsHistory)
            s.park()
            XCTAssertFalse(s.loadsHistory)
            s.unpark()
            let back = await eventually { link.sockets.count == 3 && s.isLive }
            XCTAssertTrue(back)
            XCTAssertEqual(link.sockets[2].isResume, !slow)
        }
    }

    /// The socket had gone by itself, so nothing was cut: the server may have written no more than what came. It keeps
    /// the stream for 60 s from then on, not from when the pane was left.
    func testALoadThatDroppedByItselfBeforeThePaneWasLeftResumes() async {
        for (away, resumes) in [(59, true), (61, false)] {
            let link = FakeLink()
            let (s, _) = await halfway(link)
            s.control.measureForTesting(0.3)
            let log = logs.last!, dropped = s.now()
            log.held.insert(s.resumeDelay)
            link.sockets[0].drop()
            let waits = await eventually { log.asked.contains(s.resumeDelay) }
            XCTAssertTrue(waits)
            XCTAssertTrue(s.loadsHistory)
            s.now = { dropped + .seconds(30) }
            s.park()
            s.now = { dropped + .seconds(away) }
            s.unpark()
            let back = await eventually { link.sockets.count == 2 && s.isLive }
            XCTAssertTrue(back)
            XCTAssertEqual(link.sockets[1].isResume, resumes, "\(away) s")
            log.release(s.resumeDelay)
        }
    }

    func testAPaneThatOpensSaysSoOnceBeforeItDials() async {
        let link = FakeLink()
        let (s, sink) = stream(link)
        var opened: [Int] = []
        s.onOpening = { opened.append(link.sockets.count) }
        s.start()
        _ = await eventually { sink.statuses.last == .live }
        link.sockets[0].push(Wire.opening)
        _ = await eventually { !s.isFenced }
        XCTAssertEqual(opened, [0])
        // Back from the park with its stream kept, and after a drop, nothing opens.
        s.park()
        s.unpark()
        _ = await eventually { link.sockets.count == 2 && s.isLive }
        link.plans = [.reject(0x01)]
        link.sockets[1].drop()
        _ = await eventually { link.sockets.count == 4 && s.isLive }
        XCTAssertEqual(opened, [0])
        // The server no longer has the stream.
        link.plans = [.reject(0x01)]
        s.park()
        s.unpark()
        _ = await eventually { link.sockets.count == 6 && s.isLive }
        XCTAssertEqual(opened, [0, 5])
    }

    // MARK: The first screen (`owesFirstScreen`)

    func testTheFirstScreenIsOwedUntilTheSnapshotCanBeDrawn() async {
        let link = FakeLink()
        let (s, sink) = stream(link)
        XCTAssertFalse(s.owesFirstScreen)
        s.start()
        XCTAssertTrue(s.owesFirstScreen, "from the turn it starts in")
        _ = await eventually { sink.statuses.last == .live }
        link.sockets[0].push(Snapshots.envelope)
        await settle()
        XCTAssertTrue(s.owesFirstScreen)
        // Cut before READY: the RESUME brings the rest of it.
        link.sockets[0].drop()
        let resumed = await eventually { link.sockets.count == 2 && s.isLive }
        XCTAssertTrue(resumed)
        XCTAssertTrue(link.sockets[1].isResume)
        XCTAssertTrue(s.owesFirstScreen)
        link.sockets[1].push(Snapshots.record(tag: 5))
        let given = await eventually { !s.owesFirstScreen }
        XCTAssertTrue(given, "at READY, before the history")
        XCTAssertEqual(sink.snapshots, 0)
    }

    func testAPaneWithAScreenOwesNoneOverAResume() async {
        let link = FakeLink()
        let (s, sink) = await halfway(link)
        link.sockets[0].push(Self.rest)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        // A fresh start that never came to its HELLO, then the RESUME after all.
        await failResumeAndReconnect(s, link)
        XCTAssertTrue(link.sockets[2].isResume)
        XCTAssertFalse(s.owesFirstScreen)
        s.park()
        s.unpark()
        XCTAssertFalse(s.owesFirstScreen)
        let resumed = await eventually { link.sockets.count == 4 && s.isLive }
        XCTAssertTrue(resumed)
        XCTAssertFalse(s.owesFirstScreen)
        XCTAssertEqual(sink.snapshots, 1)
    }

    func testAScreenReadAsTextIsAFirstScreenToo() async {
        let link = FakeLink()
        let (s, sink) = stream(link)
        s.snapshotRestoreFailed(of: s.snapshotSerial)
        link.held = [Self.format]
        s.start()
        let asked = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(asked)
        XCTAssertTrue(s.owesFirstScreen)
        link.release()
        let given = await eventually { !s.owesFirstScreen }
        XCTAssertTrue(given)
        XCTAssertEqual(sink.screens, ["text"])
    }

    /// The snapshot failed and the text that stands in for it was cut: the RESUME brings no screen.
    func testAScreenReadThatWasCutIsStillOwedAfterTheResume() async {
        let link = FakeLink()
        let (s, sink) = stream(link)
        s.start()
        let live = await eventually { sink.statuses.last == .live }
        XCTAssertTrue(live)
        link.sockets[0].push(Snapshots.envelope)
        await settle()
        link.held = [Self.format]
        s.snapshotRestoreFailed(of: s.snapshotSerial)
        link.sockets[0].push(Wire.resize())
        let reads = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(reads)
        link.sockets[0].drop()
        let resumed = await eventually { link.sockets.count == 2 && s.isLive && link.waitingCount == 2 }
        XCTAssertTrue(resumed)
        XCTAssertTrue(link.sockets[1].isResume)
        XCTAssertTrue(s.owesFirstScreen)
        link.held = []
        while link.waitingCount > 0 { link.release() }
        let given = await eventually { !s.owesFirstScreen }
        XCTAssertTrue(given)
        XCTAssertEqual(sink.screens, ["text"])
    }

    /// Only a pane on screen that can still get one is waited for.
    func testAPaneOffScreenOrClosedOwesTheScreenNothing() async {
        let link = FakeLink()
        let (s, sink) = stream(link)
        s.start()
        let live = await eventually { sink.statuses.last == .live }
        XCTAssertTrue(live)
        XCTAssertEqual(s.control.firstScreenOwed, true)
        s.isOnScreen = false
        XCTAssertNil(s.control.firstScreenOwed)
        s.isOnScreen = true
        link.sockets[0].drop(code: 4000)
        let closed = await eventually { sink.statuses.last == .ended("pane closed") }
        XCTAssertTrue(closed)
        XCTAssertEqual(s.control.firstScreenOwed, false)
    }

    // MARK: A snapshot that can't be restored

    func testAFailedRestoreIsFencedUntilItsScreenReadIsDrawn() async {
        let link = FakeLink()
        let (s, sink) = await restoring(link)
        link.held = [Self.format]
        s.snapshotRestoreFailed(of: s.snapshotSerial)
        sink.finishParsing()
        let asked = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(asked)
        await assertStaysFenced(s, link, "the pane shows nothing yet")
        link.release()
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        XCTAssertEqual(sink.screens, ["text"])
    }

    func testAPaneParkedBeforeItsSnapshotIsDecodedHasNoScreenToTypeAt() async {
        let link = FakeLink()
        let (s, sink) = await restoring(link)
        s.park()
        s.unpark()
        XCTAssertEqual(sink.raisedOver, [false, false], "the pane is still blank")
        s.send(text: "k")
        sink.finishParsing()
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        await settle()
        XCTAssertEqual(link.written, [], "typed over nothing")
        // Decoded: the next return has a screen.
        s.park()
        s.unpark()
        XCTAssertEqual(sink.raisedOver.last, true)
    }

    /// The pane shows one screen while the next snapshot is decoded, and parks and comes back
    /// before that is done: a key typed at the old screen goes only if the new one is the same.
    func testAKeyTypedOverAPendingRestoreAfterAParkNeedsTheSameScreen() async {
        for same in [false, true] {
            let link = FakeLink()
            let (s, sink) = stream(link)
            s.start()
            await catchUp(s, link)
            sink.parsesLate = true
            sink.screenItHeld = same
            s.restart()
            let opened = await eventually { link.sockets.count == 2 && s.isLive }
            XCTAssertTrue(opened)
            link.sockets[1].push(Wire.opening)
            let has = await eventually { sink.snapshots == 2 && sink.waitingForParse > 0 }
            XCTAssertTrue(has)
            s.park()
            s.unpark()
            s.send(text: "k")
            let resumed = await eventually { link.sockets.count == 3 && s.isLive }
            XCTAssertTrue(resumed)
            XCTAssertTrue(link.sockets[2].isResume)
            sink.finishParsing()
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.written, same ? ["k"] : [], "same screen: \(same)")
        }
    }

    /// The first snapshot is still being decoded when the fence's cap runs out; the answer to
    /// that comes when a restart's snapshot is in and not decoded.
    func testACapFromBeforeARestartDoesNotLowerTheFence() async {
        let link = FakeLink()
        let (s, sink) = await restoring(link)
        try? await Task.sleep(for: s.fence.timing.cap + .milliseconds(100))
        await settle()
        let old = sink.waitingForParse
        s.restart()
        let opened = await eventually { link.sockets.count == 2 && s.isLive }
        XCTAssertTrue(opened)
        link.sockets[1].push(Wire.opening)
        let has = await eventually { sink.snapshots == 2 && sink.waitingForParse > old }
        XCTAssertTrue(has)
        sink.finishOldest(old)
        await settle()
        XCTAssertTrue(s.isFenced, "the new snapshot is not decoded")
        sink.finishParsing()
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
    }

    /// The failure comes while a fresh start waits for its ticket: that start still collects a
    /// snapshot, which goes by unused, and the screen is read once.
    func testAFailureReportedDuringAFreshStartIsReadOnce() async {
        let link = FakeLink()
        let (s, sink) = await restoring(link)
        link.held = ["data.connect"]
        link.sockets[0].drop(code: 1013)
        let asked = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(asked)
        s.snapshotRestoreFailed(of: s.snapshotSerial)
        sink.finishParsing()
        link.held = []
        link.release()
        let opened = await eventually { link.sockets.count == 2 && s.isLive }
        XCTAssertTrue(opened)
        await settle()
        XCTAssertTrue(s.isFenced)
        link.sockets[1].push(Wire.opening)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        XCTAssertEqual(sink.screens, ["text"])
        XCTAssertEqual(link.count(Self.format), 1)
    }

    private enum Away: CaseIterable { case down, handshake, parked }

    func testAFailureReportedWithNoLiveStreamIsReadAfterTheResume() async {
        for away in Away.allCases {
            let link = FakeLink()
            let (s, sink) = await restoring(link)
            switch away {
            case .down:
                link.disconnect()
                link.sockets[0].drop()
                let waits = await eventually { s.waitingForControl }
                XCTAssertTrue(waits)
            case .handshake:
                link.plans = [.silent]
                link.sockets[0].drop()
                let sent = await eventually { link.sockets.count == 2 && link.sockets[1].isResume }
                XCTAssertTrue(sent)
            case .parked:
                s.park()
            }
            link.held = [Self.format]
            s.snapshotRestoreFailed(of: s.snapshotSerial)
            sink.finishParsing()
            await settle()
            XCTAssertEqual(link.count(Self.format), 0, "\(away): no stream to read beside")
            switch away {
            case .down: link.connect()
            case .handshake: link.sockets[1].push(FakeLink.welcome())
            case .parked: s.unpark()
            }
            let resumed = await eventually { link.sockets.count == 2 && s.isLive }
            XCTAssertTrue(resumed, "\(away)")
            XCTAssertTrue(link.sockets[1].isResume, "\(away)")
            await assertStaysFenced(s, link, "\(away): nothing is drawn yet")
            link.held = []
            while link.waitingCount > 0 { link.release() }
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down, "\(away)")
            XCTAssertEqual(sink.screens, ["text"], "\(away)")
            XCTAssertEqual(link.count(Self.format), 1, "\(away)")
            if away == .parked { XCTAssertEqual(sink.raisedOver.last, false, "the pane came back with no screen") }
        }
    }

    func testAFailureFromBeforeARestartLeavesTheNewSnapshotAlone() async {
        let link = FakeLink()
        let (s, sink) = stream(link)
        s.start()
        await catchUp(s, link)
        let old = s.snapshotSerial
        s.restart()
        s.snapshotRestoreFailed(of: old)
        let opened = await eventually { link.sockets.count == 2 && s.isLive }
        XCTAssertTrue(opened)
        link.sockets[1].push(Wire.opening)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        XCTAssertFalse(s.ghosttySnapshotFailed)
        XCTAssertEqual(sink.snapshots, 2)
        XCTAssertEqual(sink.screens, [])
    }

    // MARK: A screen drawn as text

    /// The text is with the sink and not parsed yet when the pane parks and comes back: what the
    /// user sees is a blank pane, or the screen before it.
    func testAKeyTypedBeforeADrawnTextIsParsedStaysHere() async {
        for hadScreen in [false, true] {
            let link = FakeLink()
            let (s, sink) = stream(link)
            if hadScreen {
                s.start()
                await catchUp(s, link)
            }
            sink.parsesLate = true
            s.snapshotRestoreFailed(of: s.snapshotSerial)
            if !hadScreen { s.start() }
            let drawn = await eventually { s.isLive && sink.screens == ["text"] }
            XCTAssertTrue(drawn)
            s.park()
            s.unpark()
            XCTAssertEqual(sink.raisedOver.last, hadScreen)
            s.send(text: "k")
            let resumed = await eventually { link.sockets.count == 2 && s.isLive }
            XCTAssertTrue(resumed)
            sink.finishParsing()
            let down = await eventually { !s.isFenced }
            XCTAssertTrue(down)
            await settle()
            XCTAssertEqual(link.written, [], "had a screen: \(hadScreen)")
            // Parsed: from here on it is the pane's screen.
            s.park()
            s.unpark()
            XCTAssertEqual(sink.raisedOver.last, true)
        }
    }
}
