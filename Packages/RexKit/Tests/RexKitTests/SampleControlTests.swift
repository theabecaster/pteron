import XCTest
@_spi(Sample) @testable import RexKit

/// The sample computer's control API, through a real `RexControl`.
@MainActor
final class SampleControlTests: XCTestCase {
    private var h: SampleHarness!

    override func setUp() async throws { h = SampleHarness() }
    override func tearDown() async throws {
        await h.close()
        h = nil
    }

    func testHandshakeWelcomesTheClient() async throws {
        let c = try await h.connect(bootstrap: false)
        XCTAssertEqual(c.state, .connected)
        XCTAssertEqual(c.negotiatedRevision, RexControl.apiRevision)
        XCTAssertEqual(c.serverRevision, RexControl.apiRevision)
        XCTAssertEqual(c.maxMessageBytes, 1 << 20)
        XCTAssertTrue(c.clientID?.hasPrefix("client:sample-") == true)
        XCTAssertEqual(h.trace.first, "welcome")
    }

    func testBootstrapAttachAndView() async throws {
        let c = try await h.connect(bootstrap: false)
        let boot = try await c.call("session.bootstrap", ["attach_all": true])
        XCTAssertEqual(boot.str("client_id"), c.clientID)
        XCTAssertEqual(boot.obj("server_status")?.str("host_id"), SampleWire.hostID)
        let listed = boot.obj("attach_all")?.arr("sessions") ?? []
        XCTAssertEqual(listed.compactMap { $0.str("label") }, ["web-app", "api", "notes"])

        let expected = [("web-app", ["filters", "dev", "tests"]), ("api", ["auth", "shell"]), ("notes", ["shell"])]
        for (s, (label, tabs)) in zip(listed, expected) {
            let attach = try await c.call("session.attach", ["session_id": s.str("session_id")!])
            let view = SessionView(try XCTUnwrap(attach.obj("view")))
            XCTAssertEqual(view.label, label)
            XCTAssertEqual(view.windows.map(\.label), tabs)
            XCTAssertEqual(view.activeWindowID, view.windows.first?.id)
            for w in view.windows {
                let blocks = w.allBlocks
                XCTAssertFalse(blocks.isEmpty)
                XCTAssertTrue(blocks.allSatisfy(\.isTerminal))
                XCTAssertEqual(Set(w.layout?.leaves.map(\.id) ?? []), Set(blocks.map(\.id)))
                XCTAssertEqual(w.focusedBlockID, blocks.first?.id)
            }
            let viewed = try await c.call("session.view", ["session_id": view.sessionID])
            let again = SessionView(try XCTUnwrap(viewed.obj("view")))
            XCTAssertEqual(again.revision, view.revision)
        }
        // The dev tab is a split: the log beside a shell, side by side.
        let dev = try h.tab("web-app", "dev")
        XCTAssertEqual(dev.blockIDs.count, 2)
        let view = SessionView(try await c.call("session.view", ["session_id": dev.sessionID]).obj("view")!)
        let split = try XCTUnwrap(view.window(dev.windowID)?.layout?.splits.first)
        XCTAssertEqual(split.direction, "horizontal")
        XCTAssertEqual(split.ratio, 0.5, accuracy: 0.001, "even, so both halves stay legible beside an iPad's sidebar")
    }

    func testUnknownMethodIsNotFound() async throws {
        let c = try await h.connect()
        for method in ["nothing.here", "com.superlogical.terminal.ports"] {
            do {
                let notes = try h.tab("notes", "shell")
                try await c.call(method, ["session_id": notes.sessionID, "block_id": notes.blockIDs[0]])
                XCTFail("\(method) answered")
            } catch let e as RexError {
                XCTAssertEqual(e.code, "method_not_found", method)
            }
        }
        // The connection stays up, and the next call is answered.
        let version = try await c.call("server.version")
        XCTAssertEqual(version.str("platform"), "unknown")
    }

    /// A new shell starts in the folder it is given, and in the home folder when that isn't one.
    func testANewShellStartsInTheFolderNamed() async throws {
        let c = try await h.connect()
        let sid = try h.tab("web-app", "filters").sessionID
        func opened(in folder: String) async throws -> String? {
            let made = try await c.call("session.new_window", ["session_id": sid, "layout": [
                "block": ["flavor": "com.superlogical.terminal.shell", "options": ["cwd": folder] as JSONObject] as JSONObject] as JSONObject])
            let block = try XCTUnwrap((made["block_ids"] as? [String])?.first)
            return try await c.blockCall("com.superlogical.terminal.process", session: sid, block: block).obj("foreground")?.str("cwd")
        }
        let notes = SampleFiles.absolute("~/notes")
        let there = try await opened(in: notes)
        XCTAssertEqual(there, notes)
        let gone = try await opened(in: "/no/such/folder")
        XCTAssertEqual(gone, SampleFiles.home)
    }

    /// Every layout change answers once, bumps the session's revision, says so in an event, and
    /// the events of a connection are numbered with no gap.
    func testLayoutOpsUpdateViewRevisionAndSeq() async throws {
        let c = try await h.connect()
        let web = try h.tab("web-app", "filters")
        let sid = web.sessionID
        var revision = try await view(c, sid).revision

        func changed(_ what: String, file: StaticString = #filePath, line: UInt = #line) async throws -> SessionView {
            let v = try await view(c, sid)
            XCTAssertGreaterThan(v.revision, revision, what, file: file, line: line)
            let seen = await eventually { self.viewChanged(sid).contains(v.revision) }
            XCTAssertTrue(seen, "\(what): no session_view_changed for \(v.revision)", file: file, line: line)
            revision = v.revision
            return v
        }

        let made = try await c.call("session.new_window", ["session_id": sid, "layout": "single", "focus": true, "window_label": "build"])
        let win = try XCTUnwrap(made.str("window_id"))
        let first = try XCTUnwrap((made["block_ids"] as? [String])?.first)
        var v = try await changed("new_window")
        XCTAssertEqual(v.windows.last?.label, "build")
        XCTAssertEqual(v.activeWindowID, win)

        let split = try await c.call("session.new_split", ["session_id": sid, "anchor_id": first, "direction": "vertical",
                                                          "side": "after", "ratio": 0.5, "focus": true, "layout": "auto"])
        let second = try XCTUnwrap((split["block_ids"] as? [String])?.first)
        v = try await changed("new_split")
        XCTAssertEqual(v.window(win)?.orderedBlockIDs, [first, second])
        XCTAssertEqual(v.window(win)?.layout?.splits.first?.direction, "vertical")

        try await c.call("session.set_window_label", ["session_id": sid, "window_id": win, "label": "server"])
        v = try await changed("set_window_label")
        XCTAssertEqual(v.window(win)?.label, "server")

        try await c.call("session.focus_block", ["session_id": sid, "block_id": first])
        v = try await changed("focus_block")
        XCTAssertEqual(v.window(win)?.focusedBlockID, first)

        try await c.call("session.zoom_block", ["session_id": sid, "block_id": first, "zoom": true])
        v = try await changed("zoom_block")
        XCTAssertEqual(v.window(win)?.zoomedBlockID, first)
        try await c.call("session.zoom_block", ["session_id": sid, "block_id": first, "zoom": false])
        v = try await changed("unzoom")
        XCTAssertNil(v.window(win)?.zoomedBlockID)

        try await c.call("session.resize_pane", ["session_id": sid, "direction": "vertical",
                                                 "before_block_id": first, "after_block_id": second, "ratio": 0.3])
        v = try await changed("resize_pane")
        XCTAssertEqual(v.window(win)?.layout?.splits.first?.ratio ?? 0, 0.3, accuracy: 0.001)

        try await c.call("session.swap_blocks", ["session_id": sid, "block_id": first, "other_block_id": second])
        v = try await changed("swap_blocks")
        XCTAssertEqual(v.window(win)?.orderedBlockIDs, [second, first])

        try await c.call("session.move_block", ["session_id": sid, "block_id": first, "anchor_block_id": web.blockIDs[0],
                                                "direction": "horizontal", "side": "after"])
        v = try await changed("move_block")
        XCTAssertEqual(v.window(win)?.orderedBlockIDs, [second])
        XCTAssertEqual(v.window(web.windowID)?.orderedBlockIDs, [web.blockIDs[0], first])

        let moved = try await c.call("session.move_window", ["session_id": sid, "window_id": win, "before_window_id": web.windowID])
        v = try await changed("move_window")
        XCTAssertEqual(moved.int("revision"), v.revision)
        XCTAssertEqual(v.windows.first?.id, win)

        try await c.call("block.close", ["session_id": sid, "block_id": first, "undoable_for_secs": 60])
        v = try await changed("block.close")
        XCTAssertEqual(v.window(web.windowID)?.orderedBlockIDs, [web.blockIDs[0]])
        let undone = try await c.call("client.undo_close", [:])
        XCTAssertEqual(undone.str("block_id"), first)
        v = try await changed("undo_close")
        XCTAssertEqual(v.window(web.windowID)?.orderedBlockIDs, [web.blockIDs[0], first])
        XCTAssertFalse(h.types().contains("block_closed"), "a pane held for Undo is not freed")

        try await c.call("session.close_window", ["session_id": sid, "window_id": win, "undoable_for_secs": 0])
        v = try await changed("close_window")
        XCTAssertNil(v.window(win))
        do {
            try await c.call("client.undo_close", [:])
            XCTFail("nothing was left to undo")
        } catch let e as RexError {
            XCTAssertEqual(e.code, "not_found")
        }

        try await c.call("session.focus_window", ["session_id": sid, "window_id": try h.tab("web-app", "tests").windowID])
        v = try await changed("focus_window")
        XCTAssertEqual(v.activeWindowID, try h.tab("web-app", "tests").windowID)

        try await c.call("session.set_label", ["session_id": sid, "label": "frontend"])
        v = try await changed("set_label")
        XCTAssertEqual(v.label, "frontend")

        // A tab moves to another session: both revisions move on.
        let notes = try h.tab("notes", "shell")
        let notesBefore = try await view(c, notes.sessionID).revision
        let transfer = try await c.call("session.transfer_window", ["session_id": sid, "window_id": web.windowID,
                                                                   "to_session_id": notes.sessionID, "focus": true])
        v = try await changed("transfer_window")
        XCTAssertNil(v.window(web.windowID))
        let notesView = try await view(c, notes.sessionID)
        XCTAssertGreaterThan(notesView.revision, notesBefore)
        XCTAssertEqual(transfer.int("to_revision"), notesView.revision)
        XCTAssertEqual(notesView.activeWindowID, web.windowID)

        // Sessions: create, move, destroy and undo.
        let created = try await c.call("session.create", ["label": "scratch", "initial_windows": 1])
        let scratch = try XCTUnwrap(created.str("session_id"))
        try await c.call("session.move", ["session_id": scratch, "before_session_id": sid])
        let order = try await c.call("session.list").arr("sessions").compactMap { $0.str("label") }
        XCTAssertEqual(order, ["scratch", "frontend", "api", "notes"])
        try await c.call("session.destroy", ["session_id": scratch, "undoable_for_secs": 60])
        let restored = try await c.call("client.undo_close", [:])
        XCTAssertEqual(restored.str("session_id"), scratch)

        let types = Set(h.types())
        for t in ["session_view_changed", "window_created", "block_created", "block_closed", "window_closed",
                  "window_label_changed", "active_window_changed", "session_label_changed",
                  "session_created", "session_moved", "session_destroyed"] {
            XCTAssertTrue(types.contains(t), "no \(t) event")
        }
        _ = await eventually { self.h.types().filter { $0 == "session_created" }.count == 2 }
        XCTAssertEqual(h.events[0].map(\.seq), Array(1...h.events[0].count), "the events' seq has a gap")
    }

    /// The agents' records decode to the app's statuses: blocked with the reason the app words
    /// ("Has a question", "Needs your permission"), and a generic app id.
    func testAgentStatus() async throws {
        let c = try await h.connect()
        func meta(_ tab: SampleRex.Tab) async throws -> BlockMeta {
            var m = BlockMeta()
            let r = try await c.blockCall("com.superlogical.terminal.program_status", session: tab.sessionID, block: tab.blockIDs[0])
            for rec in r.arr("records") { m.statuses[rec.str("id") ?? ""] = ProgramStatus(rec) }
            let p = try await c.blockCall("com.superlogical.terminal.process", session: tab.sessionID, block: tab.blockIDs[0])
            m.foreground = p.obj("foreground")?.str("name")
            m.title = try await c.blockCall("com.superlogical.terminal.title", session: tab.sessionID, block: tab.blockIDs[0]).str("title")
            return m
        }
        let api = try h.tab("api", "auth")
        var m = try await meta(api)
        XCTAssertEqual(m.topStatus?.state, "blocked")
        XCTAssertEqual(m.waitingWhy, "permission")
        XCTAssertEqual(m.topStatus?.app, "Agent")
        XCTAssertNil(m.agentKind, "no product's agent is named")
        XCTAssertEqual(m.foreground, "agent")

        m = try await meta(try h.tab("web-app", "filters"))
        XCTAssertEqual(m.topStatus?.state, "working")
        m = try await meta(try h.tab("web-app", "tests"))
        XCTAssertEqual(m.topStatus?.state, "done")
        m = try await meta(try h.tab("notes", "shell"))
        XCTAssertNil(m.topStatus)
        XCTAssertEqual(m.foreground, "zsh")

        // Allowed with no stream open: the script plays to its end at once, and the events say so.
        try await c.blockCall("com.superlogical.terminal.write", session: api.sessionID, block: api.blockIDs[0], args: ["data": "1"])
        let done = await eventually {
            self.h.blockEvents("program_status_changed", block: api.blockIDs[0]).last?.obj("record")?.str("state") == "done"
        }
        XCTAssertTrue(done)
        let states = h.blockEvents("program_status_changed", block: api.blockIDs[0]).compactMap { $0.obj("record")?.str("state") }
        XCTAssertEqual(states, ["done"], "a script with no one watching reports only where it ends")
        XCTAssertTrue(h.sample.isIdle)
        let after = try await meta(api)
        XCTAssertEqual(after.topStatus?.state, "done")
        XCTAssertNil(after.waitingWhy)
    }

    func testOwnershipPassesBackWhenTheClientLeaves() async throws {
        let a = try await h.connect()
        let b = try await h.connect()
        let notes = try h.tab("notes", "shell")
        try await a.blockCall("com.superlogical.terminal.resize", session: notes.sessionID, block: notes.blockIDs[0],
                              args: ["columns": 50, "rows": 20])
        try await a.call("session.own_block", ["session_id": notes.sessionID, "block_ids": notes.blockIDs, "mode": "take"])
        var size = try await b.blockCall("com.superlogical.terminal.size", session: notes.sessionID, block: notes.blockIDs[0])
        XCTAssertEqual(size.int("columns"), 50)
        XCTAssertEqual(size.str("owner"), a.clientID)
        let change = await eventually { !self.h.blockOwnerChanges(1).isEmpty }
        XCTAssertTrue(change)
        XCTAssertEqual(h.blockOwnerChanges(1).first?.owner, a.clientID)
        XCTAssertEqual(h.blockOwnerChanges(1).first?.reason, .take)

        a.disconnect()
        _ = await eventually { self.h.blockOwnerChanges(1).count == 2 }
        size = try await b.blockCall("com.superlogical.terminal.size", session: notes.sessionID, block: notes.blockIDs[0])
        XCTAssertEqual(size.int("columns"), 200)
        XCTAssertEqual(size.int("rows"), 50)
        XCTAssertNil(size.str("owner"))
    }

    func testScreenTakesBackItsOwnSizeWhenTheOwnerLeaves() async throws {
        let a = try await h.connect()
        let b = try await h.connect()
        let notes = try h.tab("notes", "shell")
        let pane = try XCTUnwrap(h.world.panes[notes.blockIDs[0]])
        // Drawn before the resize, so the screen has to follow every change of size.
        XCTAssertEqual(pane.screen.cols, 200)
        try await a.call("session.own_block", ["session_id": notes.sessionID, "block_ids": notes.blockIDs, "mode": "take"])
        try await a.blockCall("com.superlogical.terminal.resize", session: notes.sessionID, block: notes.blockIDs[0],
                              args: ["columns": 50, "rows": 20])
        XCTAssertEqual(pane.screen.cols, 50)
        XCTAssertEqual(pane.screen.rows, 20)

        a.disconnect()
        let back = await eventually { pane.screen.cols == 200 && pane.screen.rows == 50 }
        XCTAssertTrue(back, "the screen kept the departed owner's size: \(pane.screen.cols)x\(pane.screen.rows)")
        let size = try await b.blockCall("com.superlogical.terminal.size", session: notes.sessionID, block: notes.blockIDs[0])
        XCTAssertEqual(size.int("columns"), 200)
    }

    func testResetRestoresContentAndKeepsTheConnection() async throws {
        let c = try await h.connect()
        let notes = try h.tab("notes", "shell")
        let (_, sink) = try await h.stream(c, notes)
        _ = await eventually { sink.isCurrent }
        let before = try await view(c, notes.sessionID).revision
        try await c.call("session.set_label", ["session_id": notes.sessionID, "label": "renamed"])
        let generation = c.clientGeneration

        h.sample.reset()
        XCTAssertEqual(h.sample.sessions.map(\.sessionLabel), ["web-app", "web-app", "web-app", "api", "api", "notes"])
        let fresh = try h.tab("notes", "shell")
        XCTAssertNotEqual(fresh.sessionID, notes.sessionID, "ids are new after a reset")
        let heard = await eventually {
            self.h.types().filter { $0 == "session_destroyed" }.count == 3 && self.h.types().filter { $0 == "session_created" }.count == 3
        }
        XCTAssertTrue(heard, "events: \(h.types())")
        let ended = await eventually { sink.statuses.contains { if case .ended = $0 { true } else { false } } }
        XCTAssertTrue(ended, "the old pane's stream goes on")
        XCTAssertEqual(c.state, .connected)
        XCTAssertEqual(c.clientGeneration, generation)
        let v = try await view(c, fresh.sessionID)
        XCTAssertEqual(v.label, "notes")
        XCTAssertGreaterThan(v.revision, before, "a revision never goes back")
        XCTAssertEqual(h.events[0].map(\.seq), Array(1...h.events[0].count))
    }

    func testStopAllEndsConnectionsAndTimers() async throws {
        let c = try await h.connect()
        let web = try h.tab("web-app", "filters")
        let (_, sink) = try await h.stream(c, web)
        _ = await eventually { sink.isCurrent }
        h.sample.stopAll()
        XCTAssertTrue(h.sample.isIdle)
        XCTAssertTrue(h.world.clients.isEmpty)
        XCTAssertTrue(h.world.panes.values.allSatisfy { !$0.isStreaming })
        let dropped = await eventually { c.state != .connected }
        XCTAssertTrue(dropped)
    }

    // MARK: Helpers

    private func view(_ c: RexControl, _ sid: String) async throws -> SessionView {
        let r = try await c.call("session.view", ["session_id": sid])
        return SessionView(try XCTUnwrap(r.obj("view")))
    }

    private func viewChanged(_ sid: String) -> [Int] {
        h.events[0].compactMap { e in
            guard e.event.obj("payload")?.str("session_id") == sid,
                  let ev = e.event.obj("payload")?.obj("event"), ev.str("type") == "session_view_changed" else { return nil }
            return ev.obj("payload")?.int("revision")
        }
    }
}

extension SampleHarness {
    func blockOwnerChanges(_ i: Int) -> [BlockOwnerChange] {
        events[i].compactMap { e in
            guard let ev = e.event.obj("payload")?.obj("event"), ev.str("type") == "block_owner_changed" else { return nil }
            return BlockOwnerChange(ev.obj("payload") ?? [:])
        }
    }
}
