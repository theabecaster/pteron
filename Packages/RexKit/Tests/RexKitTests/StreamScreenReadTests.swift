import XCTest
@testable import RexKit

/// The screen read that stands in for a snapshot (`terminal.size`, `terminal.format`,
/// `blob_read`) and what may happen around it: a park, a resize, a history that is cut.
@MainActor
final class StreamScreenReadTests: XCTestCase {
    private static let size = "com.superlogical.terminal.size"
    private static let format = "com.superlogical.terminal.format"
    private static let blob = "com.superlogical.terminal.blob_read"

    @MainActor
    private final class Sink: TerminalSink {
        var screens: [String] = []
        /// The grid each screen was drawn on.
        var grids: [[Int]] = []
        var owners: [String?] = []
        func streamReset(cols: Int, rows: Int) { grids.append([cols, rows]) }
        func streamSnapshot(_ text: String) { screens.append(text) }
        func streamGhosttySnapshot(_ part: GhosttySnapshotPart) -> Bool { true }
        func streamFeed(_ bytes: UnsafeBufferPointer<UInt8>) {}
        func streamResized(cols: Int, rows: Int, owner: String?) { owners.append(owner) }
        func streamTheme(_ theme: JSONObject) {}
        func streamExited(code: Int?) {}
        var live = false
        func streamStatus(_ status: TerminalStream.Status) { live = status == .live }
        func streamFence(_ up: Bool, screen: Bool) {}
        func streamWhenParsed(_ done: @escaping @MainActor () -> Void) { done() }
    }

    private var streams: [TerminalStream] = []
    private var logs: [SleepLog] = []

    override func tearDown() async throws {
        for s in streams { s.stop() }
        streams = []
        for log in logs { log.release(.seconds(1)) }
        logs = []
    }

    /// A live stream whose snapshot could not be restored, with its screen read under way:
    /// `terminal.format` waits for `release`.
    private func reading(_ link: FakeLink) async -> (TerminalStream, Sink) {
        let sink = Sink()
        let (s, log) = makeStream(link: link, sink: sink)
        // Held keys do not expire by themselves here (`StreamFenceTests`).
        log.held = [s.fence.timing.heldLife]
        logs.append(log)
        streams.append(s)
        s.start()
        await catchUp(s, link)
        link.replies[Self.size] = ["columns": 80, "rows": 24, "owner": "client:mac"]
        link.replies[Self.format] = ["content": "first"]
        link.held = [Self.format]
        s.snapshotRestoreFailed(of: s.snapshotSerial)
        let asked = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(asked)
        return (s, sink)
    }

    func testAReadCutByAParkRunsAgainOnTheReturn() async {
        let link = FakeLink()
        let (s, sink) = await reading(link)
        // Counted as taken and dropped for the read: no RESUME brings it again.
        link.sockets[0].push(Array("dropped".utf8))
        await settle()
        s.park()
        link.release()
        await settle()
        XCTAssertEqual(sink.screens, [], "a parked pane draws nothing")
        link.replies[Self.format] = ["content": "second"]
        s.unpark()
        s.send(text: "k")
        let asked = await eventually { link.sockets.count == 2 && link.waitingCount == 1 }
        XCTAssertTrue(asked, "the read runs again")
        XCTAssertTrue(link.sockets[1].isResume)
        await settle()
        XCTAssertTrue(s.isFenced, "the screen is not current before the read is in")
        XCTAssertEqual(link.written, [])
        link.held = []
        link.release()
        let drawn = await eventually { sink.screens == ["second"] && !s.isFenced }
        XCTAssertTrue(drawn)
        // Once: the next return has nothing to make up for.
        s.park()
        s.unpark()
        let back = await eventually { link.sockets.count == 3 && !s.isFenced }
        XCTAssertTrue(back)
        await settle()
        XCTAssertEqual(sink.screens, ["second"])
    }

    func testADropDuringTheReadKeepsTheFenceUntilAReadIsIn() async {
        let link = FakeLink()
        let (s, sink) = await reading(link)
        for n in 2...3 {
            link.sockets.last?.drop()
            let resumed = await eventually { link.sockets.count == n && s.isFenced && sink.live }
            XCTAssertTrue(resumed)
            await settle()
            XCTAssertTrue(s.isFenced, "output is still dropped for the read")
        }
        s.send(text: "k")
        await settle()
        XCTAssertEqual(link.written, [])
        link.held = []
        while link.waitingCount > 0 { link.release() }
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        XCTAssertEqual(sink.screens, ["first"], "only the last read draws")
        XCTAssertEqual(link.written, [], "the screen was drawn anew: the key was for another one")
    }

    /// The read ends between the drop and the RESUME: what it holds would come again.
    func testAReadThatEndsBeforeTheResumeIsNotDrawn() async {
        let link = FakeLink()
        let (s, sink) = await reading(link)
        link.plans = [.silent]
        link.sockets[0].drop()
        let opened = await eventually { link.sockets.count == 2 && link.sockets[1].sent.count == 1 }
        XCTAssertTrue(opened)
        link.held = []
        link.release()
        await settle()
        XCTAssertEqual(sink.screens, [])
        link.replies[Self.format] = ["content": "second"]
        link.sockets[1].push(FakeLink.welcome())
        let drawn = await eventually { sink.screens == ["second"] && !s.isFenced }
        XCTAssertTrue(drawn)
    }

    func testAPongDuringTheReadLeavesTheFenceUp() async {
        let link = FakeLink()
        let (s, sink) = await reading(link)
        s.wake()
        await settle()
        XCTAssertTrue(s.isFenced)
        link.release()
        let drawn = await eventually { sink.screens == ["first"] && !s.isFenced }
        XCTAssertTrue(drawn)
    }

    func testAScreenLaidOutForASizeFromBeforeIsReadAgain() async {
        let link = FakeLink()
        let (_, sink) = await reading(link)
        link.sockets[0].push(Wire.resize(cols: 60, rows: 40, owner: "client:test"))
        await settle()
        link.replies[Self.size] = ["columns": 60, "rows": 40, "owner": "client:test"]
        link.replies[Self.format] = ["content": "sixty wide"]
        link.held = []
        link.release()
        let drawn = await eventually { !sink.screens.isEmpty }
        XCTAssertTrue(drawn)
        await settle()
        XCTAssertEqual(link.count(Self.format), 2)
        XCTAssertEqual(sink.screens, ["sixty wide"])
        XCTAssertEqual(sink.grids, [[60, 40]])
        XCTAssertEqual(sink.owners.last, "client:test", "and nobody is told of another client's size")
    }

    func testAResizeTheReadAlreadyKnewCostsNoSecondRead() async {
        let link = FakeLink()
        let (_, sink) = await reading(link)
        link.sockets[0].push(Wire.resize(cols: 80, rows: 24, owner: "client:test"))
        await settle()
        link.held = []
        link.release()
        let drawn = await eventually { sink.screens == ["first"] }
        XCTAssertTrue(drawn)
        await settle()
        XCTAssertEqual(link.count(Self.format), 1)
        XCTAssertEqual(sink.owners.last, "client:test")
    }

    func testAPaneThatKeepsChangingSizeIsReadThreeTimesThenDrawn() async {
        let link = FakeLink()
        let (_, sink) = await reading(link)
        for n in 1...3 {
            XCTAssertEqual(sink.screens, [])
            link.sockets[0].push(Wire.resize(cols: 60 + n, rows: 40, owner: "client:test"))
            await settle()
            link.release()
            if n < 3 {
                let again = await eventually { link.waitingCount == 1 }
                XCTAssertTrue(again, "read \(n + 1)")
            }
        }
        let drawn = await eventually { sink.screens == ["first"] }
        XCTAssertTrue(drawn, "what there is, on the size the stream said last")
        XCTAssertEqual(sink.grids, [[63, 40]])
        XCTAssertEqual(sink.owners.last, "client:test")
        await settle()
        XCTAssertEqual(link.count(Self.format), 3)
    }

    /// Rex ends the lines of a screen with CR LF, which Swift takes for one character.
    func testACutHistoryStartsAtAWholeLine() async {
        for end in ["\r\n", "\n"] {
            let link = FakeLink()
            let (_, sink) = await reading(link)
            link.replies[Self.format] = ["content": "top", "id": 1, "total": 3 << 20]
            link.replies[Self.blob] = ["data": "[31mhalf a line\(end)whole\(end)last", "eof": true]
            link.held = []
            link.release()
            let drawn = await eventually { !sink.screens.isEmpty }
            XCTAssertTrue(drawn)
            XCTAssertEqual(sink.screens, ["\u{1b}[0mwhole\(end)last"], end.debugDescription)
        }
    }
}
