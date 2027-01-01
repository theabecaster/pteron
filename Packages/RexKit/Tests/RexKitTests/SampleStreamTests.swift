import XCTest
@_spi(Sample) @testable import RexKit

/// The sample's terminal data stream, through a real `TerminalStream` and at the socket.
@MainActor
final class SampleStreamTests: XCTestCase {
    private var h: SampleHarness!

    override func tearDown() async throws {
        await h?.close()
        h = nil
    }

    /// Attach, the screen read, the fence coming down, typed input and its echo.
    func testStreamAttachFenceInputEcho() async throws {
        h = SampleHarness()
        let c = try await h.connect()
        let notes = try h.tab("notes", "shell")
        let (stream, sink) = try await h.stream(c, notes)

        let current = await eventually { sink.isCurrent }
        XCTAssertTrue(current, "the fence never came down")
        XCTAssertTrue(sink.snapshots.last?.contains("This week") == true, "the screen read misses the opening command")
        XCTAssertEqual(sink.resizes.first?.cols, 200)
        XCTAssertEqual(sink.resizes.first?.rows, 50)
        XCTAssertTrue(stream.ghosttySnapshotFailed, "the sample sends no Ghostty snapshot")

        // Two writes in a row: the first is answered, so the second is not held behind it.
        XCTAssertTrue(stream.send(text: "echo hello sample\r"))
        XCTAssertTrue(stream.send(text: "pwd\r"))
        let echoed = await eventually { sink.fedText.contains("/Users/sample/notes") }
        XCTAssertTrue(echoed, "no echo: \(sink.fedText.debugDescription)")
        XCTAssertTrue(sink.fedText.contains("hello sample"))

        // Each write is answered before its echo leaves, so the queue's one write in flight
        // never waits for the echo.
        let order = h.trace.filter { $0 == "response com.superlogical.terminal.write" || $0.hasPrefix("output ") }
        XCTAssertEqual(order.filter { $0.hasPrefix("response") }.count, 2)
        XCTAssertEqual(order.first, "response com.superlogical.terminal.write", "output left before the first write's answer")
        for (i, o) in order.enumerated() where o.hasPrefix("response") {
            XCTAssertTrue(order.indices.contains(i + 1) && order[i + 1].hasPrefix("output "), "no echo right after write \(i)")
        }
    }

    /// The sample's pong, too, comes behind what the pane has not read.
    func testAPausedSamplePaneIsNotCurrentBeforeItReadAll() async throws {
        h = SampleHarness()
        let c = try await h.connect()
        let (stream, sink) = try await h.stream(c, try h.tab("notes", "shell"))
        let current = await eventually { sink.isCurrent }
        XCTAssertTrue(current)
        stream.pauseReading()
        stream.send(text: "echo one\r")
        stream.send(text: "echo two\r")
        await settle()
        stream.wake()
        await settle()
        XCTAssertTrue(stream.isFenced)
        stream.resumeReading()
        let down = await eventually { !stream.isFenced }
        XCTAssertTrue(down)
        XCTAssertTrue(sink.fedText.contains("two"))
    }

    /// Fit: the client that owns the pane sets its size; the stream hears its own size back and
    /// the screen is drawn again, so the app does not fall back to mirroring.
    func testFitResizesWithOwnerThenRedraws() async throws {
        h = SampleHarness()
        let c = try await h.connect()
        let notes = try h.tab("notes", "shell")
        let (_, sink) = try await h.stream(c, notes)
        _ = await eventually { sink.isCurrent }
        let me = try XCTUnwrap(c.clientID)

        try await c.call("session.own_block", ["session_id": notes.sessionID, "block_ids": notes.blockIDs, "mode": "take"])
        let fedBefore = sink.fed.count
        try await c.blockCall("com.superlogical.terminal.resize", session: notes.sessionID, block: notes.blockIDs[0],
                              args: ["columns": 60, "rows": 20])
        let resized = await eventually { sink.resizes.last.map { $0.cols == 60 && $0.rows == 20 && $0.owner == me } == true }
        XCTAssertTrue(resized, "no resize with this client as owner")
        let redrawn = await eventually { sink.fed.count > fedBefore && sink.fedText.contains("\u{1b}[2J") }
        XCTAssertTrue(redrawn, "the screen was not drawn again after the resize")
        let size = try await c.blockCall("com.superlogical.terminal.size", session: notes.sessionID, block: notes.blockIDs[0])
        XCTAssertEqual(size.int("columns"), 60)
        XCTAssertEqual(size.str("owner"), me)

        try await c.call("session.disown_block", ["session_id": notes.sessionID, "block_ids": notes.blockIDs])
        let back = await eventually { sink.resizes.last.map { $0.cols == 200 && $0.rows == 50 && $0.owner == nil } == true }
        XCTAssertTrue(back, "disown did not give the pane its own size back")
    }

    /// The pane is taken and resized between the two calls of a screen read, its size and its
    /// text, as when a pane opens and its claim goes out beside its stream. The size read is
    /// from before the resize, and the stream has said the new one since: the old one, with no
    /// owner, must not reach the pane after it, or the pane takes it for another client's.
    func testASizeReadBeforeAResizeIsNotReportedAfterIt() async throws {
        h = SampleHarness()
        let c = try await h.connect()
        let notes = try h.tab("notes", "shell")
        let me = try XCTUnwrap(c.clientID)
        let pane = try XCTUnwrap(h.world.panes[notes.blockIDs[0]])
        var resized = false
        h.world.trace = { line in
            // The size is read and its answer is about to be handed over; the text is not asked
            // for yet.
            guard line == "response com.superlogical.terminal.size", !resized else { return }
            resized = true
            pane.own(by: me)
            pane.resize(cols: 60, rows: 20, by: me)
        }
        let (_, sink) = try await h.stream(c, notes)
        let current = await eventually { sink.isCurrent }
        XCTAssertTrue(current)
        XCTAssertTrue(resized, "the resize never fell inside the screen read")
        let said = await eventually { sink.resizes.contains { $0.cols == 60 } }
        XCTAssertTrue(said)
        let first = try XCTUnwrap(sink.resizes.firstIndex { $0.cols == 60 })
        let after = sink.resizes[first...].map { "\($0.cols)x\($0.rows) \($0.owner ?? "nobody")" }
        XCTAssertEqual(Set(after), ["60x20 \(me)"], "an older size came after the resize")
    }

    /// A take that changes no size sends no resize: a later screen read says the new owner.
    func testAScreenReadSaysAnOwnerNoResizeSaid() async throws {
        h = SampleHarness()
        let c = try await h.connect()
        let notes = try h.tab("notes", "shell")
        let (stream, sink) = try await h.stream(c, notes)
        let current = await eventually { sink.isCurrent }
        XCTAssertTrue(current)
        XCTAssertNil(sink.resizes.last?.owner)
        try await c.call("session.own_block", ["session_id": notes.sessionID, "block_ids": notes.blockIDs, "mode": "take"])
        XCTAssertNil(sink.resizes.last?.owner, "no resize says it")
        stream.resync()
        let said = await eventually { sink.resizes.last?.owner == c.clientID }
        XCTAssertTrue(said)
        XCTAssertEqual(sink.resizes.last?.cols, 200)
    }

    /// An agent at work ticks only while its pane streams; it asks its question, takes an answer
    /// and finishes, and the events follow it.
    func testAgentStatusEventsWhileStreamed() async throws {
        h = SampleHarness()
        let c = try await h.connect()
        let web = try h.tab("web-app", "filters")
        let block = web.blockIDs[0]
        let (stream, sink) = try await h.stream(c, web)
        _ = await eventually { sink.isCurrent }
        let asked = await eventually {
            self.h.blockEvents("program_status_changed", block: block).last?.obj("record")?.str("kind") == "question"
        }
        XCTAssertTrue(asked, "the agent never asked")
        let record = try XCTUnwrap(h.blockEvents("program_status_changed", block: block).last?.obj("record"))
        XCTAssertEqual(ProgramStatus(record).state, "blocked")
        XCTAssertEqual(ProgramStatus(record).app, "Agent")
        XCTAssertTrue(sink.shown.contains("Yes, on both layouts"))
        _ = await eventually { self.h.sample.isIdle }
        XCTAssertTrue(h.sample.isIdle, "a timer runs while the agent only waits")

        XCTAssertTrue(stream.send(text: "2"))
        let done = await eventually {
            self.h.blockEvents("program_status_changed", block: block).last?.obj("record")?.str("state") == "done"
        }
        XCTAssertTrue(done)
        let states = h.blockEvents("program_status_changed", block: block).compactMap { $0.obj("record")?.str("state") }
        XCTAssertEqual(Array(states.suffix(2)), ["working", "done"])
        XCTAssertTrue(sink.fedText.contains("mobile"))
    }

    /// The spinner's timer stops when the pane's data socket closes.
    func testIdleAfterDataSocketCloses() async throws {
        h = SampleHarness(timeScale: 1)
        let c = try await h.connect()
        let api = try h.tab("api", "auth")
        let (stream, sink) = try await h.stream(c, api)
        _ = await eventually { sink.isCurrent }
        let quiet = await eventually { self.h.sample.isIdle }
        XCTAssertTrue(quiet, "an agent that waits for permission needs no timer")
        XCTAssertTrue(stream.send(text: "1"))
        let ticking = await eventually { !self.h.sample.isIdle }
        XCTAssertTrue(ticking)
        stream.stop()
        let idle = await eventually { self.h.sample.isIdle }
        XCTAssertTrue(idle, "the spinner ran on after its stream closed")
        XCTAssertTrue(h.world.panes[api.blockIDs[0]]?.isStreaming == false)
    }

    // MARK: The socket

    func testWelcomeKeepsNothingAndResumeIsRefused() async throws {
        h = SampleHarness()
        let c = try await h.connect()
        let notes = try h.tab("notes", "shell")
        let r = try await c.call("data.connect", ["session_id": notes.sessionID, "block_id": notes.blockIDs[0],
                                                  "data_ref_id": "terminal", "subprotocol": "rex.data.terminal.v1"])
        let ticket = try XCTUnwrap(Self.base64url(try XCTUnwrap(r.str("ticket"))))
        XCTAssertEqual(ticket.count, 16)

        let s = try c.openDataSocket(subprotocol: "rex.data.terminal.v1")
        try await s.send(Data([0x01] + ticket))
        let welcomeData = try await s.receive()
        let welcome = [UInt8](try XCTUnwrap(welcomeData))
        XCTAssertEqual(welcome.count, 32)
        XCTAssertEqual(welcome[0], 0x81)
        XCTAssertEqual(Array(welcome[20..<24]), [0, 0, 0, 0], "a resume window is offered")
        let nonce = welcome[24..<32].enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        let firstData = try await s.receive()
        let first = String(decoding: try XCTUnwrap(firstData), as: UTF8.self)
        XCTAssertTrue(first.hasPrefix("\u{1b}_rex1;\(nonce);"), "the size does not come first")
        XCTAssertTrue(first.contains("\"type\":\"resize\""))
        s.close()

        // A RESUME: refused, whatever the token.
        let again = try c.openDataSocket(subprotocol: "rex.data.terminal.v1")
        try await again.send(Data([0x02] + welcome[1..<17] + [UInt8](repeating: 0, count: 8)))
        let refused = try await again.receive()
        XCTAssertEqual(refused.map { [UInt8]($0) }, [0x82, 0x03])

        // A ticket is good once.
        let twice = try c.openDataSocket(subprotocol: "rex.data.terminal.v1")
        try await twice.send(Data([0x01] + ticket))
        let spent = try await twice.receive()
        XCTAssertEqual(spent.map { [UInt8]($0) }, [0x82, 0x01])
    }

    /// Closing a pane ends its stream with 4000, and a waiting read ends when the socket is closed.
    func testPaneCloseEndsStreamAndCloseEndsRead() async throws {
        h = SampleHarness()
        let c = try await h.connect()
        let dev = try h.tab("web-app", "dev")
        let (_, sink) = try await h.stream(c, dev, block: 1)
        _ = await eventually { sink.isCurrent }
        try await c.call("block.close", ["session_id": dev.sessionID, "block_id": dev.blockIDs[1]])
        let ended = await eventually { sink.statuses.contains { if case .ended = $0 { true } else { false } } }
        XCTAssertTrue(ended, "statuses: \(sink.statuses)")

        let s = try c.openDataSocket(subprotocol: "rex.data.terminal.v1")
        let read = Task { try await s.receive() }
        await settle()
        s.close()
        do {
            _ = try await read.value
            XCTFail("the read went on after close")
        } catch {}
    }

    static func base64url(_ s: String) -> [UInt8]? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b).map { [UInt8]($0) }
    }
}
