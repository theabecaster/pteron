import XCTest
@testable import RexKit

/// The socket that opens beside a RESUME after a loss, for the fresh start a refusal ends in.
@MainActor
final class BesideResumeTests: XCTestCase {
    typealias Sink = StreamSnapshotHandoffTests.Sink

    private var time = ContinuousClock.now
    private var link: FakeLink!
    private var sink: Sink!
    private var stream: TerminalStream!
    private var log: SleepLog!

    /// The pane the person types in, live and with its screen, on its first socket.
    private func begin(resume: FakeLink.SocketPlan, beside: FakeLink.SocketPlan = .welcome()) async {
        link = FakeLink()
        link.supportsSpareDataSocket = true
        link.onOpen = { [unowned self] in $0.opened = time }
        sink = Sink()
        (stream, log) = makeStream(link: link, sink: sink)
        stream.now = { [unowned self] in time }
        stream.isActivePane = true
        stream.start()
        await live()
        link.sockets[0].push(Wire.opening)
        let current = await eventually { !self.stream.isFenced }
        XCTAssertTrue(current)
        XCTAssertEqual(link.sockets.count, 1)
        link.plans = [resume, beside]
    }

    override func tearDown() async throws {
        stream?.stop()
        await settle()
        (stream, sink, link, log) = (nil, nil, nil, nil)
    }

    private func live(file: StaticString = #filePath, line: UInt = #line) async {
        let live = await eventually { self.sink.statuses.last == .live }
        XCTAssertTrue(live, file: file, line: line)
    }

    /// The stream's socket is lost, and its RESUME is out, on a socket that answers nothing yet.
    private func lose(file: StaticString = #filePath, line: UInt = #line) async {
        let before = link.sockets.count
        link.sockets[before - 1].drop()
        let out = await eventually { self.link.sockets.count > before && self.link.sockets[before].isResume }
        XCTAssertTrue(out, file: file, line: line)
        await settle()
    }

    private func isGone(_ s: FakeSocket) -> Bool { s.closed || s.aborted }

    // MARK: A refusal

    func testARefusedResumeFindsASocketOpenForItsFreshStart() async {
        await begin(resume: .silent)
        await lose()
        XCTAssertEqual(link.sockets.count, 3, "the RESUME's and the one beside it")
        XCTAssertEqual(link.sockets[2].sent.count, 0)
        XCTAssertEqual(link.count("data.connect"), 1, "no ticket before the refusal")
        link.sockets[1].push([0x82, 0x03])
        await live()
        XCTAssertEqual(link.sockets.count, 3, "no third one")
        XCTAssertTrue(link.sockets[2].isHello)
        XCTAssertEqual(link.sockets[2].sent.count, 1)
        XCTAssertEqual(link.count("data.connect"), 2)
        XCTAssertTrue(stream.socketTimes.early)
        XCTAssertEqual(log.backoffs, [], "not a failed start")
    }

    /// The server closes one that said nothing for 5 s, so an old one is left and the start dials its own.
    func testOneThatIsTooOldOrEndedIsNotUsed() async {
        for ended in [false, true] {
            await begin(resume: .silent)
            await lose()
            if ended { link.sockets[2].drop(); await settle() } else { time += EarlySocket.ageLimit }
            link.sockets[1].push([0x82, 0x03])
            await live()
            XCTAssertEqual(link.sockets[2].sent.count, 0)
            XCTAssertTrue(ended || isGone(link.sockets[2]))
            XCTAssertEqual(link.sockets.count, 4)
            XCTAssertTrue(link.sockets[3].isHello)
            XCTAssertEqual(link.count("data.connect"), 2)
        }
    }

    // MARK: An answer

    func testAnAcceptedResumeClosesIt() async {
        await begin(resume: .silent)
        await lose()
        link.sockets[1].push(FakeLink.welcome())
        await live()
        await settle()
        XCTAssertEqual(link.sockets.count, 3)
        XCTAssertTrue(link.sockets[2].closed)
        XCTAssertEqual(link.sockets[2].sent.count, 0)
        XCTAssertFalse(isGone(link.sockets[1]))
        XCTAssertEqual(link.count("data.connect"), 1)
    }

    // MARK: When there is none

    func testOnlyTheActivePaneOnScreenHasOneAndNotOverSSH() async {
        for left in ["not active", "off screen", "one connection for all"] {
            await begin(resume: .silent)
            switch left {
            case "not active": stream.isActivePane = false
            case "off screen": stream.isOnScreen = false
            default: link.supportsSpareDataSocket = false
            }
            await lose()
            XCTAssertEqual(link.sockets.count, 2, left)
        }
    }

    /// A pane that was left and comes back has lost nothing: its RESUME is mostly accepted.
    func testAReturnFromTheParkHasNone() async {
        await begin(resume: .silent)
        stream.park()
        stream.unpark()
        let out = await eventually { self.link.sockets.count == 2 && self.link.sockets[1].isResume }
        XCTAssertTrue(out)
        await settle()
        XCTAssertEqual(link.sockets.count, 2)
    }

    func testAConnectionHasOneOnce() async {
        await begin(resume: .welcome())
        await lose()
        await live()
        XCTAssertEqual(link.sockets.count, 3)
        // The loss is over, and the next one on this connection dials the RESUME's alone.
        link.sockets[1].drop()
        let again = await eventually { self.link.sockets.count == 4 && self.link.sockets[3].isResume }
        XCTAssertTrue(again)
        await live()
        await settle()
        XCTAssertEqual(link.sockets.count, 4)
        // The next connection has its own.
        link.disconnect()
        link.sockets[3].drop()
        let waits = await eventually { self.stream.waitingForControl }
        XCTAssertTrue(waits)
        link.connect()
        let both = await eventually { self.link.sockets.count == 6 }
        XCTAssertTrue(both)
        XCTAssertTrue(link.sockets[4].isResume)
    }

    // MARK: Its end

    func testWhateverMovesTheStreamOnClosesIt() async {
        for step in ["park", "stop", "restart", "background", "dead"] {
            await begin(resume: .silent)
            await lose()
            XCTAssertEqual(link.sockets.count, 3, step)
            let beside = link.sockets[2]
            switch step {
            case "park": stream.park()
            case "stop": stream.stop()
            case "restart": stream.restart()
            case "background": stream.enteredBackground()
            default: stream.hostDied()
            }
            XCTAssertTrue(beside.closed, step)
            await settle()
            XCTAssertEqual(beside.sent.count, 0, step)
            stream.stop()
        }
    }

    /// No answer is no refusal: the RESUME's deadline ends both, and the stream asks the connection as ever.
    func testAResumeWithNoAnswerEndsBoth() async {
        await begin(resume: .silent)
        var deadline: CheckedContinuation<Void, Never>?
        stream.handshakeSleep = { _ in await withCheckedContinuation { deadline = $0 } }
        // The next RESUME's answer would close it too.
        let retry = TerminalStream.retryDelay(afterFailures: 1)
        log.held.insert(retry)
        await lose()
        XCTAssertEqual(link.sockets.count, 3)
        time += .seconds(ReconnectPolicy.standard.connectDeadline)
        deadline?.resume()
        let gone = await eventually { self.link.sockets[1].aborted && self.link.sockets[2].closed }
        XCTAssertTrue(gone)
        XCTAssertEqual(link.sockets[2].sent.count, 0)
        XCTAssertEqual(link.count("data.connect"), 1)
        stream.stop()
        log.release(retry)
    }
}

/// How soon a RESUME goes out and is believed.
@MainActor
final class ResumeTimeTests: XCTestCase {
    typealias Sink = StreamSnapshotHandoffTests.Sink

    private func current(_ link: FakeLink) async -> (TerminalStream, Sink, SleepLog) {
        let sink = Sink()
        let (stream, log) = makeStream(link: link, sink: sink)
        stream.start()
        _ = await eventually { sink.statuses.last == .live }
        link.sockets[0].push(Wire.opening)
        let current = await eventually { !stream.isFenced }
        XCTAssertTrue(current)
        return (stream, sink, log)
    }

    /// The pause after a drop is for a connection that may be going too. A new one is there: nothing is waited for.
    func testAWelcomeEndsThePauseBeforeTheResume() async {
        let link = FakeLink()
        let (stream, _, log) = await current(link)
        log.held.insert(stream.resumeDelay)
        link.disconnect()
        link.sockets[0].drop()
        let pauses = await eventually { log.asked.contains(stream.resumeDelay) }
        XCTAssertTrue(pauses)
        await settle()
        XCTAssertEqual(link.sockets.count, 1)
        link.connect()
        let resumed = await eventually { link.sockets.count == 2 && link.sockets[1].isResume && stream.isLive }
        XCTAssertTrue(resumed)
        log.release(stream.resumeDelay)
        await settle()
        XCTAssertEqual(link.sockets.count, 2, "the pause that ends does nothing more")
        stream.stop()
    }

    /// Without a new connection it runs to its end, and a pane that was left meanwhile dials nothing.
    func testThePauseIsKeptOtherwiseAndEndsWithThePane() async {
        for leaves in [false, true] {
            let link = FakeLink()
            let (stream, _, log) = await current(link)
            log.held.insert(stream.resumeDelay)
            link.sockets[0].drop()
            let pauses = await eventually { log.asked.contains(stream.resumeDelay) }
            XCTAssertTrue(pauses)
            await settle()
            XCTAssertEqual(link.sockets.count, 1)
            if leaves {
                stream.stop()
                link.connect()
            }
            log.release(stream.resumeDelay)
            await settle()
            XCTAssertEqual(link.sockets.count, leaves ? 1 : 2)
            stream.stop()
        }
    }

    /// A pong behind output that took as long as the link takes is no old one, as long as the phone kept its path.
    func testTheFirstPongIsHeldToTheControlConnectionsTripOfThisPath() async {
        for (known, moves, pings) in [(true, false, 1), (false, false, 2), (true, true, 2)] {
            let link = FakeLink()
            let (stream, _, _) = await current(link)
            stream.control.pathChanged(satisfied: true, expensive: false, interfaceChanged: false)
            if known { stream.control.measureForTesting(0.46) }
            var time = ContinuousClock.now
            stream.now = { time }
            link.onOpen = { $0.pingPlan = .held }
            link.sockets[0].drop()
            let asked = await eventually { link.sockets.count == 2 && link.sockets[1].waitingPings == 1 }
            XCTAssertTrue(asked)
            link.sockets[1].push(Array("missed".utf8))
            await settle()
            time += .milliseconds(550)
            if moves {
                stream.control.pathChanged(satisfied: true, expensive: false, interfaceChanged: false)
                stream.control.measureForTesting(0.46, at: SystemControlClock().uptime)
                XCTAssertNotNil(stream.control.shortestTrip)
            }
            link.sockets[1].pong()
            await settle()
            XCTAssertEqual(link.sockets[1].pings, pings, "known: \(known), moves: \(moves)")
            stream.stop()
        }
    }
}
