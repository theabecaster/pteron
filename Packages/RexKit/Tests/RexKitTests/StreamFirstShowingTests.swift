import XCTest
@testable import RexKit

/// The first showing of a pane that was loaded before (`TerminalStream.firstShown`): its screen is parsed and nobody has
/// seen it, so nothing that is typed leaves until the socket has answered, the claim is over and the screen was on the
/// display.
@MainActor
final class StreamFirstShowingTests: XCTestCase {
    private static let redrawStart = Duration.milliseconds(700)

    /// Puts its screen on the display only when the test says so.
    @MainActor
    private final class Display: TerminalSink {
        private(set) var asked = 0
        private var waiting: [@MainActor () -> Void] = []
        func presented() {
            let due = waiting
            waiting = []
            for done in due { done() }
        }
        var isAsked: Bool { !waiting.isEmpty }

        func streamPresents(_ done: @escaping @MainActor () -> Void) {
            asked += 1
            waiting.append(done)
        }
        func streamShowsScreenItHeld() -> Bool { true }
        func streamReset(cols: Int, rows: Int) {}
        func streamSnapshot(_ text: String) {}
        func streamGhosttySnapshot(_ part: GhosttySnapshotPart) -> Bool { true }
        func streamFeed(_ bytes: UnsafeBufferPointer<UInt8>) {}
        func streamResized(cols: Int, rows: Int, owner: String?) {}
        func streamTheme(_ theme: JSONObject) {}
        func streamExited(code: Int?) {}
        func streamStatus(_ status: TerminalStream.Status) {}
    }

    private var link: FakeLink!
    private var display: Display!
    private var log: SleepLog!
    private var s: TerminalStream!
    private var notices: [TerminalStream.Notice] = []

    override func setUp() async throws {
        link = FakeLink()
        make()
    }

    private func make(creator: String = "") {
        display = Display()
        (s, log) = makeStream(link: link, sink: display, creator: creator)
        s.onActionFailed = { [weak self] in self?.notices.append($0) }
        notices = []
    }

    override func tearDown() async throws {
        s.stop()
        for d in log.held { log.release(d) }
    }

    private var socket: FakeSocket { link.sockets.last! }

    /// The pane is loaded, and its socket answers only when the test says so from here on.
    private func load() async {
        s.startUnseen()
        await catchUp(s, link)
        await settle()
        socket.pingPlan = .held
    }

    private func wait(_ what: String, line: UInt = #line, _ condition: @MainActor () -> Bool) async {
        let came = await eventually(condition)
        XCTAssertTrue(came, what, line: line)
    }

    private func refused(_ key: String, _ why: String, line: UInt = #line) async {
        s.send(text: key)
        await settle()
        XCTAssertEqual(link.written, [], why, line: line)
    }

    // MARK: What it waits for

    func testAKeyIsRefusedAndSaidUntilThePongTheClaimAndTheDisplay() async {
        await load()
        s.firstShown()
        s.setClaimPending(true)
        XCTAssertTrue(s.isFenced)
        XCTAssertFalse(s.isCurrent)
        await refused("a", "typed before anything came back")
        XCTAssertEqual(notices, [.stillReconnecting], "and the person is told")
        await wait("the ping") { self.socket.waitingPings > 0 }
        socket.pong()
        await refused("b", "the claim is still out")
        XCTAssertEqual(display.asked, 0, "its screen is about to change")
        s.setClaimPending(false)
        await wait("the screen to be shown") { self.display.isAsked }
        await refused("c", "the screen is not on the display yet")
        XCTAssertTrue(s.isFenced)
        display.presented()
        await wait("the pane to be current") { self.s.isCurrent }
        s.send(text: "d")
        await wait("the first key") { self.link.written == ["d"] }
        XCTAssertEqual(notices, [.stillReconnecting], "said once")
    }

    /// The screen is the same one all along, so nothing but the refusal keeps it back.
    func testWhatWasTypedBeforeItLeavesNeverAfterIt() async {
        await load()
        socket.pingPlan = .answer
        s.send(text: "a")
        s.send(Array("b".utf8), thenAlone: [0x0d])
        s.send(text: "\u{3}")
        s.firstShown()
        await wait("its screen") { self.display.isAsked }
        display.presented()
        await wait("the pane to be current") { self.s.isCurrent }
        s.send(text: "d")
        await wait("the first key") { !self.link.written.isEmpty }
        await settle()
        XCTAssertEqual(link.written, ["d"])
    }

    /// A pane that is mirrored claims nothing, and a socket that brought bytes a moment ago may be dead all the same.
    func testWithoutAClaimItIsAskedToo() async {
        await load()
        let pings = socket.pings
        s.firstShown()
        await wait("the ping") { self.socket.pings == pings + 1 }
        await settle()
        XCTAssertTrue(s.isFenced)
        XCTAssertEqual(display.asked, 0)
    }

    /// A program that never pauses lets Ctrl-C past a fence once that is a second old. Not past this one.
    func testCtrlCDoesNotPassIt() async {
        await load()
        s.firstShown()
        log.release(.seconds(1))
        for _ in 0..<5 {
            socket.push(Array("busy\r\n".utf8))
            await settle()
        }
        s.send(text: "\u{3}")
        s.send(text: "\u{1b}[99;5u")
        await settle()
        XCTAssertEqual(link.written, [])
        XCTAssertFalse(notices.isEmpty)
    }

    func testAPaneThatNeverPausesComesDownToo() async {
        await load()
        s.firstShown()
        await wait("the ping") { self.socket.waitingPings > 0 }
        socket.pong()
        let writes = Task { [socket] in
            while !Task.isCancelled {
                socket.push(Array("busy\r\n".utf8))
                await Task.yield()
            }
        }
        await wait("its screen") { self.display.isAsked }
        display.presented()
        await wait("the pane to be current") { self.s.isCurrent }
        writes.cancel()
    }

    // MARK: The claim's resize

    /// Nobody saw the old grid, but the program redraws for the new one all the same.
    func testAProgramThatRedrawsForTheClaimIsWaitedFor() async {
        log.held = [Self.redrawStart, .milliseconds(2500)]
        await load()
        s.firstShown()
        s.setClaimPending(true)
        await wait("the ping") { self.socket.waitingPings > 0 }
        socket.pong()
        socket.push(Wire.resize(cols: 50, rows: 40, owner: link.clientID ?? ""))
        s.resizedBehindFence(cols: 50, rows: 40)
        s.setClaimPending(false)
        await wait("a ping from behind the resize") { self.socket.waitingPings > 0 }
        XCTAssertEqual(display.asked, 0, "the earlier pong says nothing of what came with the new size")
        while socket.waitingPings > 0 { socket.pong(); await settle() }
        XCTAssertEqual(display.asked, 0, "the redraw has not begun")
        await refused("a", "it would land in the middle of it")
        socket.push(Array("\u{1b}[2Jnew".utf8))
        await wait("the redrawn screen") { self.display.isAsked }
        display.presented()
        await wait("the pane to be current") { self.s.isCurrent }
    }

    /// The same where the pane is opened before its snapshot is here.
    func testAClaimDuringTheLoadWaitsForItsRedrawToo() async {
        log.held = [Self.redrawStart, .milliseconds(2500)]
        s.startUnseen()
        await wait("the HELLO") { self.link.sockets.last?.isHello == true }
        s.firstShown()
        s.setClaimPending(true)
        socket.push(Wire.opening)
        await settle()
        socket.push(Wire.resize(cols: 50, rows: 40, owner: link.clientID ?? ""))
        s.resizedBehindFence(cols: 50, rows: 40)
        s.setClaimPending(false)
        await settle()
        XCTAssertEqual(display.asked, 0, "the redraw has not begun")
        socket.push(Array("\u{1b}[2Jnew".utf8))
        await wait("the redrawn screen") { self.display.isAsked }
        display.presented()
        await wait("the pane to be current") { self.s.isCurrent }
    }

    /// The size was right already. A shell redraws nothing then, and is not waited for.
    func testAShellsClaimThatChangedNoSizeWaitsForNoRedraw() async {
        log.held = [Self.redrawStart, .milliseconds(2500)]
        await load()
        socket.pingPlan = .answer
        s.firstShown()
        s.setClaimPending(true)
        s.resizedBehindFence(cols: 80, rows: 24)
        s.setClaimPending(false)
        await wait("its screen") { self.display.isAsked }
        display.presented()
        await wait("the pane to be current") { self.s.isCurrent }
    }

    /// An agent may redraw for it all the same, and has as long as at any return.
    func testAnAgentsClaimThatChangedNoSizeWaitsForARedrawThatMayBegin() async {
        make(creator: "ext:agent")
        log.held = [Self.redrawStart, .milliseconds(2500)]
        await load()
        socket.pingPlan = .answer
        s.firstShown()
        s.setClaimPending(true)
        s.resizedBehindFence(cols: 80, rows: 24)
        s.setClaimPending(false)
        await settle()
        XCTAssertFalse(display.isAsked)
        log.release(Self.redrawStart)
        await wait("its screen") { self.display.isAsked }
        display.presented()
        await wait("the pane to be current") { self.s.isCurrent }
    }

    /// The claim goes out while the screen is on its way to the display.
    func testAScreenFromBeforeTheClaimDoesNotCount() async {
        await load()
        socket.pingPlan = .answer
        s.firstShown()
        await wait("its screen") { self.display.isAsked }
        s.setClaimPending(true)
        display.presented()
        await settle()
        XCTAssertTrue(s.isFenced)
        s.setClaimPending(false)
        await wait("the next one") { self.display.isAsked }
        XCTAssertTrue(s.isFenced)
        display.presented()
        await wait("the pane to be current") { self.s.isCurrent }
    }

    // MARK: How it begins and ends

    func testAPaneThatIsStillLoadingShowsItsScreenFirst() async {
        s.startUnseen()
        await wait("the HELLO") { self.link.sockets.last?.isHello == true }
        s.firstShown()
        await refused("a", "there is no screen at all")
        socket.push(Wire.opening)
        await wait("its screen") { self.display.isAsked }
        await refused("b", "it is not on the display yet")
        display.presented()
        await wait("the pane to be current") { self.s.isCurrent }
    }

    /// A HELLO asks for the screen of its moment. On a link whose trips are known its snapshot is the answer only for one
    /// that left once the person was there.
    func testASnapshotThatWasAskedForBeforeIsNoAnswer() async {
        for before in [true, false] {
            s.stop()
            link = FakeLink()
            make()
            s.control.serverRevision = RexAPI.snapshotAtHello
            s.control.pathChanged(satisfied: true, expensive: false, interfaceChanged: false)
            s.control.measureForTesting(0.2)
            link.onOpen = { $0.pingPlan = .held }
            link.plans = [.silent]
            s.startUnseen()
            if !before { s.firstShown() }
            await wait("the HELLO") { self.link.sockets.last?.isHello == true }
            if before { s.firstShown() }
            await settle()
            socket.push(FakeLink.welcome())
            socket.push(Wire.opening)
            if before {
                await wait("the ping") { self.socket.waitingPings > 0 }
                await settle()
                XCTAssertEqual(display.asked, 0)
                socket.pong()
            }
            await wait("its screen, before: \(before)") { self.display.isAsked }
            XCTAssertEqual(socket.pings, before ? 1 : 0)
            display.presented()
            await wait("the pane to be current") { self.s.isCurrent }
        }
    }

    /// Left before the person could see it, it still has its first showing to come.
    func testAPaneLeftBeforeItsScreenWasShownBeginsAgain() async {
        await load()
        socket.pingPlan = .answer
        s.firstShown()
        await wait("its screen") { self.display.isAsked }
        s.park()
        display.presented()
        XCTAssertTrue(s.isFirstShowing)
        s.unpark()
        await wait("the RESUME") { self.socket.isResume }
        await wait("its screen") { self.display.isAsked }
        await refused("a", "nobody has seen it")
        display.presented()
        await wait("the pane to be current") { self.s.isCurrent }
        XCTAssertFalse(s.isFirstShowing)
    }

    func testTheNextFenceIsAnyOther() async {
        await load()
        socket.pingPlan = .answer
        s.firstShown()
        await wait("its screen") { self.display.isAsked }
        display.presented()
        await wait("the pane to be current") { self.s.isCurrent }
        link.plans = [.silent]
        socket.drop()
        await wait("the RESUME") { self.link.sockets.count == 2 && self.socket.isResume }
        s.send(text: "held")
        socket.push(FakeLink.welcome())
        await wait("the held key") { self.link.written == ["held"] }
        XCTAssertEqual(display.asked, 1)
    }

    // MARK: Who shares the link

    func testQuietStreamsOffScreenDontCountForTheOthersPatience() async {
        s.startUnseen()
        await wait("its snapshot to be on its way") { self.s.isLive }
        let later = ContinuousClock.now + .seconds(11)
        s.now = { later }
        XCTAssertEqual(s.control.streamsLive, 1, "a snapshot takes its part of the link, however slow it is")
        s.now = { .now }
        await catchUp(s, link)
        await settle()
        XCTAssertEqual(s.control.streamsLive, 1, "it brought bytes a moment ago")
        s.now = { later }
        XCTAssertEqual(s.control.streamsLive, 0)
        s.firstShown()
        XCTAssertEqual(s.control.streamsLive, 1)
    }

    func testAPaneThatWasLeftCountsOnlyWhileItBringsSomething() async {
        s.start()
        await catchUp(s, link)
        await settle()
        s.isOnScreen = false
        XCTAssertEqual(s.control.streamsLive, 1)
        let later = ContinuousClock.now + .seconds(11)
        s.now = { later }
        XCTAssertEqual(s.control.streamsLive, 0)
        s.isOnScreen = true
        XCTAssertEqual(s.control.streamsLive, 1)
    }
}
