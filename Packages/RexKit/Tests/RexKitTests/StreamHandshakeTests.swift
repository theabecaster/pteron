import XCTest
@testable import RexKit

/// The wait of a handshake's deadline, ended by hand: a test says when the deadline passes.
@MainActor
final class DeadlineGate {
    /// Every deadline asked for, in order.
    private(set) var asked: [Duration] = []
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextID = 0

    var sleep: @MainActor (Duration) async -> Void {
        { [self] d in
            asked.append(d)
            nextID += 1
            let id = nextID
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiters[id] = $0 }
            } onCancel: {
                // As `Task.sleep`: a cancelled wait ends at once.
                Task { @MainActor in self.waiters.removeValue(forKey: id)?.resume() }
            }
        }
    }

    /// Deadlines that still wait.
    var waiting: Int { waiters.count }

    /// Every deadline that still waits passes now.
    func pass() {
        let w = waiters
        waiters = [:]
        for (_, c) in w { c.resume() }
    }
}

/// A data socket's handshake does not wait for ever: a terminal stream's RESUME and HELLO, a
/// file's socket, and a tunnel's. What follows a RESUME that got no answer: the token is kept,
/// the fence stays up, and the control connection says whether the host is there.
@MainActor
final class StreamHandshakeTests: XCTestCase {
    typealias Sink = StreamSnapshotHandoffTests.Sink

    private var streams: [TerminalStream] = []

    private struct Rig {
        let stream: TerminalStream
        let control: RexControl
        let sink: Sink
        let log: SleepLog
        let gate: DeadlineGate
    }

    private func rig(_ link: FakeLink, cellular: Bool = false) -> Rig {
        let control = RexControl(address: "http://127.0.0.1:9", client: ClientInfo(name: "test", version: "0", label: "test"))
        if cellular { control.pathChanged(satisfied: true, expensive: true, interfaceChanged: false) }
        let stream = TerminalStream(control: control, link: link, sessionID: "session:test", blockID: "block:test")
        let sink = Sink()
        stream.sink = sink
        let log = SleepLog()
        log.attach(to: stream)
        let gate = DeadlineGate()
        stream.handshakeSleep = gate.sleep
        streams.append(stream)
        return Rig(stream: stream, control: control, sink: sink, log: log, gate: gate)
    }

    /// A stream that is live with its screen current, then its data socket drops and the RESUME
    /// that follows gets no answer.
    private func silentResume(_ link: FakeLink, _ plan: FakeLink.SocketPlan = .silent, cellular: Bool = false) async -> Rig {
        let r = rig(link, cellular: cellular)
        r.stream.start()
        await catchUp(r.stream, link)
        link.sockets[0].push([1, 2, 3, 4, 5])
        await settle()
        link.plans = [plan]
        link.sockets[0].drop()
        let resuming = await eventually { link.sockets.count == 2 && link.sockets[1].isResume }
        XCTAssertTrue(resuming)
        XCTAssertTrue(r.stream.isFenced)
        return r
    }

    // MARK: A RESUME that never answers

    func testAResumeThatNeverAnswersIsAbortedAtTheDeadlineKeepsItsTokenAndWaitsForTheControlConnection() async {
        let link = FakeLink()
        // The control connection's answer to the check that follows is held by the test.
        var answer: CheckedContinuation<Void, Never>?
        link.onPing = { await withCheckedContinuation { answer = $0 } }
        let r = await silentResume(link)
        XCTAssertEqual(r.gate.asked, [.seconds(10), .seconds(10)], "one deadline per handshake, the connect deadline")
        XCTAssertEqual(r.gate.waiting, 1, "the first handshake's ended with its welcome")

        r.gate.pass()
        let asked = await eventually { answer != nil }
        XCTAssertTrue(asked, "the control connection is asked whether the host is there")
        XCTAssertTrue(link.sockets[1].aborted, "dropped with no close frame")
        XCTAssertFalse(link.sockets[1].closed, "no status 1000: the server keeps the stream")
        await settle()
        XCTAssertEqual(link.sockets.count, 2, "the stream asks the host for nothing by itself")
        XCTAssertTrue(r.stream.waitingForControl)
        XCTAssertTrue(r.stream.isFenced, "the fence stays up")
        XCTAssertEqual(link.written, [])
        XCTAssertEqual(r.sink.statuses.last, .reconnecting)
        XCTAssertEqual(link.count("data.connect"), 1)

        // Typed while the stream is away: held, not sent.
        XCTAssertTrue(r.stream.send(text: "x"))
        await settle()
        XCTAssertEqual(link.written, [])

        // The control connection answers: the host is there. One more RESUME, with the token
        // and the byte count kept, after the pause that follows a failed start.
        answer?.resume()
        let live = await eventually { r.sink.statuses.last == .live }
        XCTAssertTrue(live)
        XCTAssertEqual(link.sockets.count, 3)
        XCTAssertTrue(link.sockets[2].isResume)
        XCTAssertEqual(link.sockets[2].resumeCount, link.sockets[1].resumeCount)
        XCTAssertEqual(Array(link.sockets[2].sent[0][1...16]), Array(link.sockets[1].sent[0][1...16]), "the same token")
        XCTAssertEqual(link.count("data.connect"), 1, "no ticket: not a fresh start")
        XCTAssertEqual(r.log.backoffs.filter { $0 != .seconds(30) }, [.seconds(3)])
        XCTAssertFalse(r.stream.waitingForControl)

        // The stream is back with only the bytes it missed, so the screen is exact: the held
        // key goes out, once.
        let sent = await eventually { link.written == ["x"] }
        XCTAssertTrue(sent)
        await settle()
        XCTAssertEqual(link.written, ["x"], "never sent again")
        XCTAssertFalse(r.stream.isFenced)
    }

    func testWithNoPongFromTheControlConnectionTheStreamWaitsForItsWelcome() async {
        let link = FakeLink()
        link.onPing = { throw URLError(.networkConnectionLost) }
        let r = await silentResume(link)
        r.gate.pass()
        let aborted = await eventually { link.sockets[1].aborted }
        XCTAssertTrue(aborted)
        await settle()
        XCTAssertEqual(link.sockets.count, 2)
        XCTAssertTrue(r.stream.waitingForControl)
        XCTAssertEqual(r.log.backoffs, [], "no timer of the stream's own runs")

        // The host is dropped and comes back: its welcome resumes the stream.
        link.disconnect()
        link.connect()
        let live = await eventually { r.sink.statuses.last == .live }
        XCTAssertTrue(live)
        XCTAssertEqual(link.sockets.count, 3)
        XCTAssertTrue(link.sockets[2].isResume)
        XCTAssertEqual(link.count("data.connect"), 1)
    }

    /// The control connection gives its verdict (a wake) while the retry waits its pause, and
    /// the RESUME that follows times out too. There is one retry from there, not two: the
    /// first one's pause ends and it does nothing.
    func testAWakeDuringTheRetrysPauseLeavesOneRetryLaneAtThePolicysRate() async {
        let link = FakeLink()
        let r = await silentResume(link)
        // The pauses between retries pass only when the test says so.
        r.log.held = [.seconds(3), .seconds(6)]
        link.plans = [.silent, .silent, .silent]
        r.gate.pass()
        let first = await eventually { r.log.asked.contains(.seconds(3)) }
        XCTAssertTrue(first, "the retry waits 3 s")
        XCTAssertEqual(link.sockets.count, 2)

        // The wake: the control connection is there, and the stream that waited for it resumes.
        link.connect()
        let second = await eventually { link.sockets.count == 3 && link.sockets[2].isResume }
        XCTAssertTrue(second)
        // That RESUME gets no answer either.
        let waiting = await eventually { r.gate.waiting == 1 }
        XCTAssertTrue(waiting)
        r.gate.pass()
        let next = await eventually { r.log.asked.contains(.seconds(6)) }
        XCTAssertTrue(next, "the next retry waits 6 s: the policy's rate, counted over both")
        XCTAssertTrue(link.sockets[2].aborted)

        // The first retry's pause ends now. Its turn was taken: it opens nothing.
        r.log.release(.seconds(3))
        await settle()
        await settle()
        XCTAssertEqual(link.sockets.count, 3, "one lane: the old retry did nothing")
        // The one retry that counts.
        r.log.release(.seconds(6))
        let third = await eventually { link.sockets.count == 4 }
        XCTAssertTrue(third)
        XCTAssertTrue(link.sockets[3].isResume)
        await settle()
        XCTAssertEqual(link.sockets.count, 4, "exactly one")
        XCTAssertEqual(r.log.backoffs, [.seconds(3), .seconds(6)])
        XCTAssertEqual(link.count("data.connect"), 1)
        XCTAssertEqual(TerminalStream.retryDelays, [.seconds(3), .seconds(6), .seconds(12), .seconds(24), .seconds(30)])
    }

    // MARK: A socket that is ended while it opens, and says so to nobody

    func testAResumeOnASocketThatNeverOpensIsTriedAgain() async {
        let link = FakeLink()
        let r = await silentResume(link, .stuck)
        r.gate.pass()
        let live = await eventually { r.sink.statuses.last == .live }
        XCTAssertTrue(live)
        XCTAssertTrue(link.sockets[1].aborted)
        XCTAssertEqual(link.sockets.count, 3)
        XCTAssertEqual(link.sockets.last?.isResume, true)
        XCTAssertEqual(r.log.backoffs.filter { $0 != .seconds(30) }, [.seconds(3)], "the pause after any failed start")
        XCTAssertEqual(link.count("data.connect"), 1)
    }

    func testAStartOnASocketThatNeverOpensIsTriedAgain() async {
        let link = FakeLink()
        link.plans = [.stuck]
        let r = rig(link)
        r.stream.start()
        let sent = await eventually { link.sockets.first?.isHello == true }
        XCTAssertTrue(sent)
        r.gate.pass()
        let live = await eventually { r.sink.statuses.last == .live }
        XCTAssertTrue(live)
        XCTAssertTrue(link.sockets[0].closed)
        XCTAssertEqual(link.sockets.count, 2)
        XCTAssertEqual(link.count("data.connect"), 2, "a ticket is good once")
        XCTAssertEqual(r.log.backoffs.filter { $0 != .seconds(30) }, [.seconds(3)])
    }

    /// Nothing holds a stream that is over: not its deadline, and not a `send` that never returns.
    func testAStoppedStreamIsNotKeptByASocketThatNeverOpens() async {
        let link = FakeLink()
        link.plans = [.stuck]
        let control = RexControl(address: "http://127.0.0.1:9", client: ClientInfo(name: "test", version: "0", label: "test"))
        var stream: TerminalStream? = TerminalStream(control: control, link: link, sessionID: "session:test", blockID: "block:test")
        let gate = DeadlineGate()
        stream?.handshakeSleep = gate.sleep
        stream?.start()
        let sent = await eventually { link.sockets.first?.isHello == true }
        XCTAssertTrue(sent)
        weak let gone = stream
        stream?.stop()
        stream = nil
        let freed = await eventually { gone == nil && gate.waiting == 0 }
        XCTAssertTrue(freed)
        XCTAssertTrue(link.sockets[0].closed)
    }

    /// A socket that is ended lets go of the send that waits on it: no attempt of many leaves one behind.
    func testEveryAttemptOnASocketThatNeverOpensIsLetGo() async {
        let link = FakeLink()
        link.defaultPlan = .stuck
        link.keepsSockets = false
        let opened = Opened(), before = FakeSocket.stuckSends
        link.onOpen = { opened.sockets.append(Weak($0)) }
        let r = rig(link)
        r.stream.start()
        for attempt in 1...4 {
            let waits = await eventually { opened.sockets.count == attempt && opened.sockets[attempt - 1].socket?.isHello == true && r.gate.waiting == 1 }
            XCTAssertTrue(waits, "attempt \(attempt)")
            await settle()
            r.gate.pass()
        }
        let last = await eventually { opened.sockets.count == 5 && opened.sockets[4].socket?.isHello == true }
        XCTAssertTrue(last)
        r.stream.stop()
        let gone = await eventually { opened.sockets.allSatisfy { $0.socket == nil } }
        XCTAssertTrue(gone, "\(opened.sockets.count { $0.socket != nil }) sockets are kept")
        XCTAssertEqual(FakeSocket.stuckSends, before)
    }

    private struct Weak {
        weak var socket: FakeSocket?
        init(_ socket: FakeSocket) { self.socket = socket }
    }
    private final class Opened { var sockets: [Weak] = [] }

    /// Whatever moves the stream on ends the handshake, its deadline and its socket: a RESUME's is dropped, so the
    /// server keeps the stream, and a HELLO's closed, so it keeps none.
    func testParkStopAndRestartEndAHandshakeAsItsDeadlineDoes() async {
        let ways: [(String, (TerminalStream) -> Void)] = [
            ("park", { $0.park() }), ("stop", { $0.stop() }), ("restart", { $0.restart() }),
        ]
        for (name, end) in ways {
            for fresh in [true, false] {
                let link = FakeLink(), what = "\(name), fresh: \(fresh)"
                let r: Rig
                if fresh {
                    link.plans = [.stuck]
                    r = rig(link)
                    r.stream.start()
                    let sent = await eventually { link.sockets.first?.isHello == true }
                    XCTAssertTrue(sent)
                } else {
                    r = await silentResume(link, .stuck)
                }
                let socket = link.sockets[link.sockets.count - 1]
                await settle()
                link.held = ["data.connect"]
                link.defaultPlan = .silent
                let asked = r.gate.asked.count
                end(r.stream)
                let ended = await eventually { r.gate.waiting == r.gate.asked.count - asked }
                XCTAssertTrue(ended, "\(what): \(r.gate.waiting) deadlines wait")
                XCTAssertEqual(socket.aborted, !fresh, what)
                XCTAssertEqual(socket.closed, fresh, what)
                r.stream.stop()
            }
        }
    }

    /// The answer is there and the stream hasn't taken it: the socket still ends, once, and in the handshake's way.
    func testAnAnswerNobodyTookYetLeavesNoSocketOpen() async {
        let ways: [(String, (TerminalStream) -> Void)] = [
            ("park", { $0.park() }), ("stop", { $0.stop() }), ("restart", { $0.restart() }), ("a dead host", { $0.hostDied() }),
        ]
        for (name, end) in ways {
            for fresh in [true, false] {
                for turns in 0..<12 {
                    let link = FakeLink(), what = "\(name), fresh: \(fresh), \(turns) turns"
                    let r: Rig
                    if fresh {
                        link.plans = [.silent]
                        r = rig(link)
                        r.stream.start()
                        let sent = await eventually { link.sockets.first?.isHello == true }
                        XCTAssertTrue(sent)
                    } else {
                        r = await silentResume(link)
                    }
                    let socket = link.sockets[link.sockets.count - 1]
                    await settle()
                    link.held = ["data.connect"]
                    link.defaultPlan = .silent
                    let live = r.sink.statuses.filter { $0 == .live }.count
                    socket.push(FakeLink.welcome())
                    for _ in 0..<turns { await Task.yield() }
                    let taken = r.sink.statuses.filter { $0 == .live }.count > live
                    end(r.stream)
                    await settle()
                    XCTAssertEqual(socket.ends, 1, what)
                    if !taken { XCTAssertEqual(socket.closed, fresh, what) }
                    XCTAssertFalse(r.stream.isLive, what)
                    r.stream.stop()
                }
            }
        }
    }

    /// The computer is gone in the middle of a handshake: its socket ends once, a HELLO's and a RESUME's in its own way.
    func testADeadHostEndsAHandshakeOnce() async {
        for fresh in [true, false] {
            let rig = WeakRig(.sockets, .threeG), what = "fresh: \(fresh)"
            await rig.start(history: 1000)
            let before = rig.transport.panes.count
            if fresh { rig.pane.stream.restart() } else { rig.transport.panes[0].push(close: 1001) }
            await rig.until(5, step: 0.01) { rig.transport.panes.count > before }
            let socket = rig.transport.panes[before]
            socket.flow.down.isStuck = true
            await rig.clock.advance(by: 1)
            XCTAssertFalse(rig.pane.stream.isLive, what)
            XCTAssertEqual(socket.ends, [], what)
            rig.control.dropForTesting(unreachable: true)
            await rig.clock.advance(by: 0.5)
            XCTAssertEqual(socket.ends, [fresh ? .frame(1000) : .frame(nil)], what)
            await rig.stop()
        }
    }

    /// A RESUME that failed is dropped without status 1000, which would end the stream at the server.
    func testAResumeWithABadAnswerIsNotClosed() async {
        let link = FakeLink()
        let r = await silentResume(link)
        link.defaultPlan = .silent
        link.sockets[1].push([0x7f])
        let over = await eventually { link.sockets[1].aborted || link.sockets[1].closed }
        XCTAssertTrue(over)
        XCTAssertFalse(link.sockets[1].closed)
        r.stream.stop()
    }

    /// The answer and the deadline come in the same moment: one of them counts, and the other does nothing.
    func testAWelcomeAndTheDeadlineAreNeverBothTaken() async {
        for fresh in [true, false] {
            for turns in 0..<12 {
                let link = FakeLink()
                let r: Rig
                if fresh {
                    link.plans = [.silent]
                    r = rig(link)
                    r.stream.start()
                    let sent = await eventually { link.sockets.first?.isHello == true }
                    XCTAssertTrue(sent)
                } else {
                    r = await silentResume(link)
                }
                let socket = link.sockets[link.sockets.count - 1]
                await settle()
                socket.push(FakeLink.welcome())
                for _ in 0..<turns { await Task.yield() }
                r.gate.pass()
                let live = await eventually { r.sink.statuses.last == .live }
                XCTAssertTrue(live)
                let stayed = link.sockets.last === socket
                XCTAssertEqual(socket.closed || socket.aborted, !stayed, "fresh \(fresh), \(turns) turns")
                r.stream.stop()
            }
        }
    }

    /// The early socket is the start's own once its ticket is there, and nothing else holds it then.
    func testAnEarlySocketIsClosedByItsDeadline() async {
        for plan in [FakeLink.SocketPlan.silent, .stuck] {
            let link = FakeLink()
            link.plans = [plan]
            let r = rig(link)
            r.stream.start()
            let sent = await eventually { link.sockets.first?.isHello == true }
            XCTAssertTrue(sent)
            await settle()
            r.gate.pass()
            let again = await eventually { link.sockets.count == 2 }
            XCTAssertTrue(again)
            XCTAssertTrue(link.sockets[0].closed, "the server would keep the pane's one stream on it")
            r.stream.stop()
        }
    }

    func testAFilesHandshakeOnASocketThatNeverOpensEnds() async {
        let socket = FakeSocket(.stuck), gate = DeadlineGate()
        var failure: Error?
        Task { do { _ = try await socket.handshake(Data([1]), within: 10, sleep: gate.sleep) } catch { failure = error } }
        let waits = await eventually { gate.waiting == 1 && !socket.sent.isEmpty }
        XCTAssertTrue(waits)
        gate.pass()
        let ended = await eventually { failure is HandshakeTimeout }
        XCTAssertTrue(ended)
        XCTAssertTrue(socket.aborted)
    }

    // MARK: The deadline

    func testAnAnswerJustBeforeTheDeadlineEndsIt() async {
        let link = FakeLink()
        let r = await silentResume(link)
        link.sockets[1].push(FakeLink.welcome())
        let live = await eventually { r.sink.statuses.last == .live }
        XCTAssertTrue(live)
        let ended = await eventually { r.gate.waiting == 0 }
        XCTAssertTrue(ended, "the deadline's wait is cancelled with the first answer")
        r.gate.pass()
        await settle()
        XCTAssertFalse(link.sockets[1].aborted)
        XCTAssertFalse(link.sockets[1].closed)
        XCTAssertEqual(link.sockets.count, 2)
        XCTAssertEqual(r.sink.statuses.last, .live)
    }

    func testADeadlineOfAnEarlierStartDoesNothingToTheNextOne() async {
        let link = FakeLink()
        let r = await silentResume(link)
        // The stream starts over while the RESUME waits: its handshake belongs to the past.
        link.plans = [.silent]
        r.stream.restart()
        let fresh = await eventually { link.sockets.count == 3 && link.sockets[2].isHello }
        XCTAssertTrue(fresh)
        XCTAssertTrue(link.sockets[1].aborted, "restart ends the old socket itself")
        let one = await eventually { r.gate.waiting == 1 }
        XCTAssertTrue(one, "the old deadline is gone, the new handshake has its own")
        XCTAssertFalse(link.sockets[2].closed)
        XCTAssertFalse(link.sockets[2].aborted)
        link.sockets[2].push(FakeLink.welcome())
        let live = await eventually { r.sink.statuses.last == .live }
        XCTAssertTrue(live)
        r.gate.pass()
        await settle()
        XCTAssertFalse(link.sockets[2].closed)
        XCTAssertFalse(link.sockets[2].aborted)
        XCTAssertEqual(r.sink.statuses.last, .live)
    }

    func testAStoppedStreamsDeadlineDoesNothing() async {
        let link = FakeLink()
        let r = await silentResume(link)
        r.stream.stop()
        await settle()
        r.gate.pass()
        await settle()
        XCTAssertEqual(link.sockets.count, 2)
        XCTAssertTrue(link.sockets[1].aborted, "the stop ended it")
        XCTAssertEqual(r.gate.waiting, 0)
    }

    // MARK: The background

    func testInTheBackgroundAHandshakeIsGivenUpNothingFiresAndTheReturnMakesAFreshOne() async {
        let link = FakeLink()
        let r = await silentResume(link)
        r.control.enteredBackground()
        let aborted = await eventually { link.sockets[1].aborted }
        XCTAssertTrue(aborted, "given up as the deadline would: no close frame, the token kept")
        XCTAssertFalse(link.sockets[1].closed)
        await settle()
        XCTAssertEqual(r.gate.waiting, 0, "no deadline waits in the background")
        r.gate.pass()
        await settle()
        XCTAssertEqual(link.sockets.count, 2, "and nothing opens there")
        XCTAssertTrue(r.stream.waitingForControl)
        XCTAssertTrue(r.stream.isFenced)
        XCTAssertEqual(r.log.backoffs, [])

        // Back, and the control connection is there again: one RESUME, with a deadline of its own.
        let before = r.gate.asked.count
        r.control.wake()
        link.connect()
        let live = await eventually { r.sink.statuses.last == .live }
        XCTAssertTrue(live)
        XCTAssertEqual(link.sockets.count, 3)
        XCTAssertTrue(link.sockets[2].isResume)
        XCTAssertEqual(link.sockets[2].resumeCount, link.sockets[1].resumeCount)
        XCTAssertEqual(r.gate.asked.count, before + 1)
        XCTAssertEqual(link.count("data.connect"), 1)
    }

    // MARK: The numbers

    func testOnCellularTheDeadlineIsFifteenSeconds() async {
        let link = FakeLink()
        let r = await silentResume(link, cellular: true)
        XCTAssertEqual(r.gate.asked, [.seconds(15), .seconds(15)])
        XCTAssertEqual(ReconnectPolicy.standard.connectDeadline, 10)
        XCTAssertEqual(ReconnectPolicy.standard.connectDeadlineExpensive, 15)
    }

    // MARK: A HELLO that never answers

    func testAHelloThatNeverAnswersIsClosedAndIsAFailedStartLikeAnyOther() async {
        let link = FakeLink()
        link.plans = [.silent]
        let r = rig(link)
        r.stream.start()
        let opened = await eventually { link.sockets.count == 1 && link.sockets[0].isHello }
        XCTAssertTrue(opened)
        r.gate.pass()
        let again = await eventually { link.sockets.count == 2 }
        XCTAssertTrue(again)
        XCTAssertTrue(link.sockets[0].closed, "status 1000 ends a stream the server may have opened for it")
        XCTAssertFalse(link.sockets[0].aborted)
        XCTAssertEqual(r.log.backoffs, [.seconds(3)], "the pause after a failed start")
        XCTAssertTrue(link.sockets[1].isHello)
        XCTAssertEqual(link.count("data.connect"), 2)
        XCTAssertTrue(r.sink.statuses.contains { if case .failed = $0 { return true } else { return false } })
    }

    // MARK: A file's socket

    func testAnUploadWhoseHandshakeGetsNoAnswerIsLostAtTheDeadlineNotLeftWaiting() async {
        let link = FakeLink()
        link.replies["com.superlogical.terminal.upload_begin"] = ["ticket": "AAECAwQFBgcICQoLDA0ODw", "expires_in_ms": 60000]
        link.defaultPlan = .silent
        let uploader = FileUploader(link: link, sessionID: "session:s", blockID: "block:b")
        uploader.sleep = { _ in await Task.yield() }
        let gate = DeadlineGate()
        uploader.handshakeSleep = gate.sleep
        let data = Data([1, 2, 3])
        let task = Task { @MainActor () -> FileUploader.Failure? in
            do {
                try await uploader.send([FileUploader.Item(name: "a", size: 3) { DataSource(data) }], progress: { _, _ in })
                return nil
            } catch {
                return error as? FileUploader.Failure
            }
        }
        // Each try waits for its answer; the deadline ends each, and the batch is given up
        // at the limit of tries, as for any lost connection.
        for _ in 0...FileUploader.retryLimit {
            let waiting = await eventually { gate.waiting > 0 }
            XCTAssertTrue(waiting)
            gate.pass()
            await settle()
        }
        let failure = await task.value
        guard case .lost = failure else { return XCTFail("\(String(describing: failure))") }
        XCTAssertEqual(link.sockets.count, FileUploader.retryLimit + 1)
        XCTAssertTrue(link.sockets.allSatisfy(\.aborted))
        XCTAssertEqual(gate.asked.first, .seconds(10))
    }

    func testADownloadWhoseHandshakeGetsNoAnswerIsLostAtTheDeadline() async {
        let link = FakeLink()
        link.replies["com.superlogical.terminal.download_begin"] = [
            "ticket": "AAECAwQFBgcICQoLDA0ODw", "path": "/tmp/a", "name": "a", "size": 3,
        ]
        link.defaultPlan = .silent
        let d = FileDownloader(link: link, sessionID: "session:s", blockID: "block:b")
        let gate = DeadlineGate()
        d.handshakeSleep = gate.sleep
        let task = Task { @MainActor () -> FileDownloader.Failure? in
            do {
                _ = try await d.download(path: "a", limit: 100, write: { _ in }, progress: { _, _ in })
                return nil
            } catch {
                return error as? FileDownloader.Failure
            }
        }
        let waiting = await eventually { gate.waiting == 1 }
        XCTAssertTrue(waiting)
        gate.pass()
        let failure = await task.value
        guard case .lost = failure else { return XCTFail("\(String(describing: failure))") }
        XCTAssertTrue(link.sockets[0].aborted)
        XCTAssertEqual(gate.asked, [.seconds(10)])
    }

    // MARK: A tunnel's connection

    /// On real sockets: the server takes the connection and never answers the HELLO.
    func testATunnelConnectionWithNoWelcomeEndsAtItsDeadline() async throws {
        let server = try FakeRexServer()
        server.answersData = false
        let address = try await server.start()
        defer { server.stop() }
        let base = try XCTUnwrap(RexControl.webSocketBase(for: address))
        let session = TunnelSession(base: base, handshakeDeadline: { 0.4 }, gate: { true })
        defer { session.invalidate() }
        let began = ContinuousClock.now
        do {
            _ = try await session.open(ticket: "AAECAwQFBgcICQoLDA0ODw")
            XCTFail("a connection with no welcome opened")
        } catch {
            let took = ContinuousClock.now - began
            XCTAssertGreaterThanOrEqual(took, .milliseconds(350))
            XCTAssertLessThan(took, .seconds(8), "ended by the deadline, long before any system timeout")
        }
    }

    /// The WELCOME comes as the deadline drops the connection: nobody gets a connection that is dropped.
    func testATunnelsWelcomeAndItsDeadlineAreNeverBothTaken() async throws {
        let socket = LateTunnelSocket()
        let session = TunnelSession(dialer: LateTunnelDialer(socket: socket), handshakeDeadline: { 0.05 }, gate: { true })
        do {
            _ = try await session.open(ticket: "AAECAwQFBgcICQoLDA0ODw")
            XCTFail("a dropped connection opened")
        } catch {
            XCTAssertTrue(error is HandshakeTimeout)
        }
    }

    /// Its WELCOME is read only once the connection was dropped.
    private final class LateTunnelSocket: TunnelSocket, @unchecked Sendable {
        // `@unchecked`: the stream is made once, and is safe to use from any thread.
        private let dropped = AsyncStream<Void>.makeStream()
        func send(_ data: Data) async throws {}
        func receive() async throws -> Data? {
            for await _ in dropped.stream { break }
            return await Data(FakeLink.welcome())
        }
        func ping() async throws {}
        func close() {}
        func abort() { dropped.continuation.yield() }
        var closeCode: Int { 0 }
    }

    private struct LateTunnelDialer: TunnelDialer {
        let socket: LateTunnelSocket
        func dial() -> any TunnelSocket { socket }
        func abortAll() {}
        func invalidate() {}
    }

    // MARK: A dead host's file socket (spec test 8)

    /// The control socket dies with no answer: a file's data socket to the same host, open and
    /// waiting, is dropped with it, as a terminal's and a tunnel's are.
    func testADeadControlSocketDropsAFilesDataSocketToo() async throws {
        let server = try FakeRexServer()
        let address = try await server.start()
        defer { server.stop() }
        let real = RexControl(address: address, client: ClientInfo(name: "test", version: "0", label: "test"))
        try await real.connect()
        let socket = try real.openDataSocket(subprotocol: BytesStream.subprotocol)
        XCTAssertEqual(real.dataSocketsOpened, 1)
        // Nothing answers a file's HELLO here, so the socket waits.
        let waiting = Task { @MainActor () -> Bool in
            do {
                try await socket.send(Data([0x01]))
                _ = try await socket.receive()
                return false
            } catch {
                return true
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        real.dropForTesting(unreachable: true)
        let ended = expectation(description: "the file's socket ended")
        Task {
            let failed = await waiting.value
            XCTAssertTrue(failed)
            ended.fulfill()
        }
        await fulfillment(of: [ended], timeout: 3)
        real.disconnect()
    }
}
