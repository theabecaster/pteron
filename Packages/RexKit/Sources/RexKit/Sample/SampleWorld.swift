import CoreGraphics
import Foundation

/// The sample computer's state, and its answers to the control API: sessions, tabs and their
/// layouts, the panes, the clients that are connected and the events they get.
///
/// Everything runs on the main actor, as `RexControl` and `TerminalStream` do: a request is
/// handled in the turn it is sent, and its answer reaches `RexControl` through the socket's
/// read, in a later turn. Output a request makes (an echo, a redraw) goes to the panes' data
/// sockets only once the answer has been handed over (`Reply.after`), so a write is answered
/// before its echo arrives.
@MainActor
final class SampleWorld {
    final class Window {
        let id: String
        var label: String
        var layout: SampleLayout?
        var focused: String?
        var zoomed: String?

        init(id: String, label: String, layout: SampleLayout) {
            self.id = id
            self.label = label
            self.layout = layout
            focused = layout.leaves.first
        }

        var blocks: [String] { layout?.leaves ?? [] }
    }

    final class Session {
        let id: String
        var label: String
        let cwd: String
        var windows: [Window] = []
        var active: String?
        var revision = 0

        init(id: String, label: String, cwd: String) {
            self.id = id
            self.label = label
            self.cwd = cwd
        }

        func window(_ id: String?) -> Window? { windows.first { $0.id == id } }
        func window(containing block: String) -> Window? { windows.first { $0.blocks.contains(block) } }
    }

    /// What `client.undo_close` can bring back, for a minute. As in Rex, `block_closed` says that a
    /// block was freed, so a close that is held here sends none.
    private enum Closed {
        case block(session: String, window: String, block: String, layout: SampleLayout)
        case window(session: String, Window, index: Int)
        case session(Session, index: Int)
    }

    /// The answer to a request, and what to do once it is handed to the client.
    struct Reply {
        var result: Result<JSONObject, SampleWire.Failure>
        var after: (@MainActor () -> Void)?
    }

    private(set) var sessions: [Session] = []
    private(set) var panes: [String: SamplePane] = [:]
    private(set) var clients: [SampleClient] = []
    private var dataSockets: [SampleDataSocket] = []
    private var tickets: [String: (pane: String, client: String)] = [:]
    private var closed: [(item: Closed, at: Date)] = []
    private var nextID = 0
    private var nextClient = 0
    /// One count for every session's revision, kept across `reset()`, so a view is never older
    /// than one read before it.
    private var revisions = 0
    private var inRequest = false
    private var pendingEvents: [JSONObject] = []
    private var dirty: [SamplePane] = []

    /// Hears what leaves the sample, in order: `response <method>`, `event <type>` and
    /// `output <block>`. For tests; nil in the app.
    var trace: ((String) -> Void)?

    /// Every wait of the sample is this many times as long: 1 in the app, less in tests.
    let timeScale: Double

    /// A window's grid, in cells, for the panes' sizes when nobody owns them: a laptop's Rex
    /// window at its usual text size.
    static let windowGrid = (cols: 200.0, rows: 50.0)
    static let undoLife: TimeInterval = 60

    init(timeScale: Double = 1) {
        self.timeScale = timeScale
        build()
    }

    func sleep(seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(max(seconds * timeScale, 0.001) * 1_000_000_000))
    }

    // MARK: Building

    private func id(_ kind: String) -> String {
        nextID += 1
        return "\(kind):\(nextID)"
    }

    private func build() {
        for spec in SampleContent.sessions {
            let s = Session(id: id("session"), label: spec.label, cwd: spec.cwd)
            for tab in spec.tabs {
                let ids = tab.panes.map { makePane($0, cwd: spec.cwd) }
                var layout = SampleLayout.leaf(ids[0])
                for next in ids.dropFirst() {
                    layout = .split(id: id("split"), direction: "horizontal", ratio: tab.ratio, before: layout, after: .leaf(next))
                }
                let w = Window(id: id("window"), label: tab.label, layout: layout)
                s.windows.append(w)
                relayout(w)
            }
            s.active = s.windows.first?.id
            revisions += 1
            s.revision = revisions
            sessions.append(s)
        }
    }

    private func makePane(_ spec: SampleContent.Pane, cwd: String) -> String {
        let pid = id("block")
        let pane: SamplePane
        switch spec {
        case .shell(let opening):
            pane = SamplePane(id: pid, world: self, cwd: cwd) { SampleShell(cwd: cwd, opening: opening) }
        case .agent(let make):
            pane = SamplePane(id: pid, world: self, cwd: cwd, program: make)
        case .log(let process, let title, let lines):
            pane = SamplePane(id: pid, world: self, cwd: cwd) { SampleLog(process: process, title: title, lines: lines) }
        }
        panes[pid] = pane
        return pid
    }

    /// Sets each pane's size from its place in the window.
    private func relayout(_ w: Window) {
        guard let layout = w.layout else { return }
        for (id, r) in layout.rects() {
            panes[id]?.setNatural(cols: Int((Self.windowGrid.cols * r.width).rounded()),
                                  rows: Int((Self.windowGrid.rows * r.height).rounded()))
        }
    }

    /// Back to the content the sample starts with, under new ids. Connections stay: their
    /// clients hear every old session end and the new ones begin, as when sessions are closed
    /// and made on a computer. The old panes' streams end as a closed pane's do (4000).
    func reset() {
        for s in dataSockets { s.serverClose(code: 4000) }
        dataSockets = []
        tickets = [:]
        for p in panes.values { p.stopTicking() }
        let old = sessions
        sessions = []
        panes = [:]
        closed = []
        for s in old { emit(SampleWire.top("session_destroyed", ["session_id": s.id])) }
        build()
        for s in sessions {
            emit(SampleWire.top("session_created", ["session": ["session_id": s.id, "label": s.label] as JSONObject]))
        }
    }

    /// Ends every connection and stream: no timer runs and nothing waits afterwards. A
    /// `RexControl` on the sample sees its connection close and tries again by its backoff.
    func stopAll() {
        for c in clients { c.socket?.drop(code: .goingAway) }
        clients = []
        for s in dataSockets { s.serverClose(code: 1001) }
        dataSockets = []
        tickets = [:]
        for p in panes.values { p.stopTicking() }
    }

    var isIdle: Bool { panes.values.allSatisfy { !$0.isTicking } }

    // MARK: Clients

    func makeControlSocket() -> SampleControlSocket {
        nextClient += 1
        let client = SampleClient(id: "client:sample-\(nextClient)", world: self)
        let socket = SampleControlSocket(client: client)
        client.socket = socket
        return socket
    }

    func clientJoined(_ c: SampleClient) { clients.append(c) }

    /// A client's connection ended: its panes go back to their own size, and its streams end.
    func clientLeft(_ c: SampleClient) {
        clients.removeAll { $0 === c }
        tickets = tickets.filter { $0.value.client != c.id }
        for s in dataSockets where s.clientID == c.id { s.serverClose(code: 1001) }
        for p in panes.values {
            // Disowned first: the size it had comes from what this client asked for, so the
            // screen sees the change back to the pane's own size.
            let owned = p.disown(by: c.id)
            p.forget(client: c.id)
            guard owned else { continue }
            ownerChanged(p, owner: nil, previous: c.id, reason: "disconnect")
        }
        flushDirty()
    }

    // MARK: Events

    /// Sends an event to every client that asked for events: after the answer, when a request
    /// made it.
    private func emit(_ event: JSONObject) {
        if inRequest { pendingEvents.append(event) } else { for c in clients { c.event(event) } }
    }

    func endRequest() {
        inRequest = false
        let events = pendingEvents
        pendingEvents = []
        for e in events { for c in clients { c.event(e) } }
    }

    func blockEvent(_ pane: SamplePane, _ name: String, _ payload: JSONObject) {
        guard let s = session(holding: pane.id) else { return }
        emit(SampleWire.blockEvent(s.id, block: pane.id, name: name, payload))
    }

    /// The session's view changed: a newer revision, the events that say what, and the
    /// panes' new sizes.
    private func changed(_ s: Session, _ events: [(String, JSONObject)] = []) {
        revisions += 1
        s.revision = revisions
        for (type, payload) in events { emit(SampleWire.inSession(s.id, type, payload)) }
        emit(SampleWire.inSession(s.id, "session_view_changed", ["revision": s.revision]))
        for w in s.windows { relayout(w) }
    }

    private func ownerChanged(_ p: SamplePane, owner: String?, previous: String?, reason: String) {
        guard let s = session(holding: p.id) else { return }
        var e: JSONObject = ["block_id": p.id, "reason": reason]
        e["owner"] = owner ?? NSNull()
        e["previous"] = previous ?? NSNull()
        changed(s, [("block_owner_changed", e)])
    }

    func markDirty(_ p: SamplePane) {
        if !dirty.contains(where: { $0 === p }) { dirty.append(p) }
    }

    func flushDirty() {
        let d = dirty
        dirty = []
        for p in d { p.flush() }
    }

    // MARK: Data sockets

    func makeDataSocket() -> SampleDataSocket { SampleDataSocket(world: self) }

    func redeem(ticket: [UInt8]) -> (pane: SamplePane, client: String)? {
        guard let t = tickets.removeValue(forKey: Self.base64url(ticket)),
              let pane = panes[t.pane], session(holding: t.pane) != nil else { return nil }
        return (pane, t.client)
    }

    func socketOpened(_ s: SampleDataSocket, pane: SamplePane) {
        dataSockets.append(s)
        pane.attach(s)
    }

    func socketClosed(_ s: SampleDataSocket, pane: SamplePane?) {
        dataSockets.removeAll { $0 === s }
        pane?.detach(s)
    }

    static func base64url(_ b: [UInt8]) -> String {
        Data(b).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    // MARK: Lookups

    func session(holding block: String) -> Session? { sessions.first { $0.window(containing: block) != nil } }

    private func session(_ p: JSONObject, _ key: String = "session_id") throws -> Session {
        guard let id = p.str(key) else { throw SampleWire.Failure.badRequest("\(key) is required") }
        guard let s = sessions.first(where: { $0.id == id }) else { throw SampleWire.Failure.sessionNotFound(id) }
        return s
    }

    private func window(_ s: Session, _ p: JSONObject, _ key: String = "window_id") throws -> Window {
        guard let id = p.str(key) else { throw SampleWire.Failure.badRequest("\(key) is required") }
        guard let w = s.window(id) else { throw SampleWire.Failure.notFound("window \(id)") }
        return w
    }

    /// The block a block method names, in a tab of its session.
    private func pane(_ p: JSONObject, _ key: String = "block_id") throws -> SamplePane {
        guard let id = p.str(key) else { throw SampleWire.Failure.badRequest("\(key) is required") }
        guard let pane = panes[id], session(holding: id) != nil else { throw SampleWire.Failure.notFound("block \(id)") }
        return pane
    }

    static func foreground(_ process: String, pane: String) -> JSONObject {
        let n = Int(pane.split(separator: ":").last ?? "") ?? 0
        return ["name": process, "pid": 41_000 + n * 7]
    }

    // MARK: Views

    func view(_ s: Session) -> JSONObject {
        var v: JSONObject = ["session_id": s.id, "label": s.label, "revision": s.revision, "windows": s.windows.map(window)]
        if let a = s.active { v["active_window_id"] = a }
        return v
    }

    private func window(_ w: Window) -> JSONObject {
        var o: JSONObject = ["window_id": w.id, "label": w.label]
        if let f = w.focused { o["focused_block_id"] = f }
        if let z = w.zoomed {
            o["tiled_zoomed_block_id"] = z
            if w.focused == z { o["zoomed_block_id"] = z }
        }
        var layer: JSONObject = [
            "kind": "tiled", "layer_id": "layer:\(w.id)", "bounds": [0, 0, 1, 1],
            "blocks": w.blocks.map { SampleWire.block($0, label: panes[$0]?.title ?? "", owner: panes[$0]?.owner) },
        ]
        if let l = w.layout { layer["layout"] = l.json() }
        o["layers"] = [layer]
        return o
    }

    private var sessionList: [JSONObject] { sessions.map { ["session_id": $0.id, "label": $0.label] } }

    // MARK: Requests

    func handle(_ method: String, _ p: JSONObject, from client: SampleClient) -> Reply {
        inRequest = true
        let result: Result<JSONObject, SampleWire.Failure>
        do {
            result = .success(try answer(method, p, client))
        } catch let f as SampleWire.Failure {
            result = .failure(f)
        } catch {
            result = .failure(.badRequest("\(error)"))
        }
        guard !dirty.isEmpty else { return Reply(result: result, after: nil) }
        return Reply(result: result, after: { [weak self] in self?.flushDirty() })
    }

    private func answer(_ method: String, _ p: JSONObject, _ client: SampleClient) throws -> JSONObject {
        let terminal = "com.superlogical.terminal."
        if method.hasPrefix(terminal) {
            return try blockMethod(String(method.dropFirst(terminal.count)), method, p, client)
        }
        switch method {
        case "session.bootstrap":
            client.bootstrapped = true
            return ["client_id": client.id, "server_status": SampleWire.serverStatus(sessions: sessions.count),
                    "attach_all": ["sessions": sessionList] as JSONObject]
        case "session.attach", "session.view":
            return ["view": view(try session(p))]
        case "session.list":
            return ["sessions": sessionList]
        case "block_creator.list": return SampleWire.creators
        case "hosts.list": return SampleWire.hosts
        case "server.version": return SampleWire.version
        case "server.whoami": return SampleWire.whoami
        case "server.status": return SampleWire.serverStatus(sessions: sessions.count)
        case "client.keymap":
            // Rex's defaults are the app's own layer, with no configuration file over them.
            let bindings = (p["defaults"] as? [Any])?.compactMap { $0 as? JSONObject }.first?["bindings"] ?? [Any]()
            return ["bindings": bindings, "actions": [Any](),
                    "config": ["hash": "sample", "instance_id": SampleWire.instanceID] as JSONObject]
        case "client.list":
            return ["clients": clients.map { ["client_id": $0.id, "info": $0.info, "connection_state": "connected"] as JSONObject }]
        case "client.reply":
            return [:]
        case "client.action":
            if p.str("action") == "com.superlogical.terminal.clear", p.str("block_id") != nil { try pane(p).clear() }
            return ["client_actions": [Any]()]
        case "data.connect":
            return try connect(p, client)
        case "session.own_block", "session.disown_block":
            return try ownership(method, p, client)
        case "client.undo_close":
            return try undoClose()
        default:
            return try layout(method, p)
        }
    }

    private func blockMethod(_ name: String, _ method: String, _ p: JSONObject, _ client: SampleClient) throws -> JSONObject {
        let pane = try self.pane(p)
        let args = p.obj("args") ?? [:]
        switch name {
        case "size":
            var r: JSONObject = ["columns": pane.size.cols, "rows": pane.size.rows]
            if let o = pane.owner { r["owner"] = o }
            return r
        case "format":
            if args.str("format") == "text" {
                return ["content": pane.screen.text(trim: args.bool("trim") == true)]
            }
            let content = pane.screen.render()
            pane.screenRead()
            return ["content": content]
        case "write":
            guard let data = args.str("data") else { throw SampleWire.Failure.badRequest("data is required") }
            pane.type(data)
            return [:]
        case "resize":
            guard let c = args.int("columns"), let r = args.int("rows") else { throw SampleWire.Failure.badRequest("columns and rows are required") }
            pane.resize(cols: c, rows: r, by: client.id)
            return [:]
        case "clear":
            pane.clear()
            return [:]
        case "title":
            return ["title": pane.title]
        case "process":
            var process = Self.foreground(pane.process, pane: pane.id)
            process["cwd"] = SampleFiles.absolute(pane.cwd)
            return ["foreground": process]
        case "program_status":
            return ["records": pane.status.map { [$0.record] } ?? []]
        case "input_mode":
            // A prompt in raw mode, as zsh's line editor and an agent's input keep it.
            return ["echo": false, "canonical": false]
        default:
            throw SampleWire.Failure.methodNotFound(method)
        }
    }

    private func connect(_ p: JSONObject, _ client: SampleClient) throws -> JSONObject {
        let pane = try self.pane(p)
        guard p.str("subprotocol") == "rex.data.terminal.v1", (p.str("data_ref_id") ?? "terminal") == "terminal" else {
            throw SampleWire.Failure.badRequest("only a terminal stream is offered")
        }
        let bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
        let key = Self.base64url(bytes)
        tickets[key] = (pane.id, client.id)
        return ["ticket": key, "expires_in_ms": 60_000]
    }

    private func ownership(_ method: String, _ p: JSONObject, _ client: SampleClient) throws -> JSONObject {
        _ = try session(p)
        let ids = (p["block_ids"] as? [Any])?.compactMap { $0 as? String } ?? []
        var blocks: [JSONObject] = []
        for id in ids {
            let pane = try self.pane(["block_id": id])
            if method == "session.own_block" {
                let previous = pane.own(by: client.id)
                if previous != client.id { ownerChanged(pane, owner: client.id, previous: previous, reason: p.str("mode") ?? "take") }
            } else if pane.disown(by: client.id) {
                ownerChanged(pane, owner: nil, previous: client.id, reason: "disown")
            }
            var b: JSONObject = ["block_id": id]
            b["owner"] = pane.owner ?? NSNull()
            blocks.append(b)
        }
        return ["blocks": blocks]
    }

    // MARK: Layout

    /// A shell in the folder the request names (`cwd`), else in the session's.
    private func newShell(in s: Session, _ p: JSONObject = [:]) -> String {
        let cwd = p.obj("layout")?.obj("block")?.obj("options")?.str("cwd")
        return makePane(.shell(opening: []), cwd: cwd.map { SampleFiles.resolve($0, from: "~") } ?? s.cwd)
    }

    private func layout(_ method: String, _ p: JSONObject) throws -> JSONObject {
        switch method {
        case "session.create":
            let s = Session(id: id("session"), label: p.text("label") ?? "\(sessions.count + 1)", cwd: "~")
            let block = newShell(in: s)
            let w = Window(id: id("window"), label: "", layout: .leaf(block))
            s.windows = [w]
            s.active = w.id
            revisions += 1
            s.revision = revisions
            sessions.append(s)
            relayout(w)
            emit(SampleWire.top("session_created", ["session": ["session_id": s.id, "label": s.label] as JSONObject]))
            return ["session_id": s.id, "window_ids": [w.id], "block_ids": [block]]

        case "session.destroy":
            let s = try session(p)
            let index = sessions.firstIndex { $0 === s } ?? sessions.count
            sessions.remove(at: index)
            for w in s.windows { closeStreams(w.blocks) }
            if (p.int("undoable_for_secs") ?? 0) > 0 { remember(.session(s, index: index)) }
            emit(SampleWire.top("session_destroyed", ["session_id": s.id]))
            return [:]

        case "session.set_label":
            let s = try session(p)
            guard let label = p.str("label") else { throw SampleWire.Failure.badRequest("label is required") }
            s.label = label
            changed(s, [("session_label_changed", ["label": label])])
            return [:]

        case "session.move":
            let s = try session(p)
            sessions.removeAll { $0 === s }
            let at = p.str("before_session_id").flatMap { b in sessions.firstIndex { $0.id == b } } ?? sessions.count
            sessions.insert(s, at: at)
            emit(SampleWire.top("session_moved", ["session_id": s.id]))
            return [:]

        case "session.new_window":
            let s = try session(p)
            let block = newShell(in: s, p)
            let w = Window(id: id("window"), label: p.str("window_label") ?? "", layout: .leaf(block))
            s.windows.append(w)
            var events: [(String, JSONObject)] = [("block_created", ["block_id": block]), ("window_created", ["window_id": w.id])]
            if p.bool("focus") ?? true {
                s.active = w.id
                events.append(("active_window_changed", ["window_id": w.id]))
            }
            changed(s, events)
            return ["window_id": w.id, "block_ids": [block], "revision": s.revision]

        case "session.close_window":
            let s = try session(p)
            let w = try window(s, p)
            let index = s.windows.firstIndex { $0 === w } ?? 0
            let held = (p.int("undoable_for_secs") ?? 0) > 0
            var events = held ? [] : w.blocks.map { ("block_closed", ["block_id": $0] as JSONObject) }
            events += removeWindow(w, from: s)
            closeStreams(w.blocks)
            if held { remember(.window(session: s.id, w, index: index)) }
            changed(s, events)
            return ["revision": s.revision]

        case "session.set_window_label":
            let s = try session(p)
            let w = try window(s, p)
            w.label = p.str("label") ?? ""
            changed(s, [("window_label_changed", ["window_id": w.id, "label": w.label])])
            return [:]

        case "session.focus_window":
            let s = try session(p)
            let w = try window(s, p)
            s.active = w.id
            changed(s, [("active_window_changed", ["window_id": w.id])])
            return [:]

        case "session.new_split":
            let s = try session(p)
            guard let anchor = p.str("anchor_id") ?? p.str("anchor_block_id"), let w = s.window(containing: anchor) else {
                throw SampleWire.Failure.notFound("anchor")
            }
            let block = newShell(in: s, p)
            let ratio = min(max(p.dbl("ratio") ?? 0.5, 0.05), 0.95)
            w.layout = w.layout?.inserting(block, at: anchor, direction: p.str("direction") ?? "horizontal",
                                           before: p.str("side") == "before", ratio: ratio, splitID: id("split"))
            w.zoomed = nil
            if p.bool("focus") ?? true { w.focused = block }
            changed(s, [("block_created", ["block_id": block])])
            return ["anchor_id": anchor, "block_ids": [block], "revision": s.revision]

        case "block.close":
            let s = try session(p)
            guard let block = p.str("block_id"), let w = s.window(containing: block), let before = w.layout else {
                throw SampleWire.Failure.notFound("block")
            }
            let held = (p.int("undoable_for_secs") ?? 0) > 0
            var events: [(String, JSONObject)] = held ? [] : [("block_closed", ["block_id": block])]
            let index = s.windows.firstIndex { $0 === w } ?? 0
            if let left = before.removing(block) {
                w.layout = left
                if w.focused == block { w.focused = left.leaves.first }
                if w.zoomed == block { w.zoomed = nil }
                if held { remember(.block(session: s.id, window: w.id, block: block, layout: before)) }
            } else {
                // The tab's last pane: the tab closes with it, and comes back whole.
                events += removeWindow(w, from: s)
                if held { remember(.window(session: s.id, w, index: index)) }
            }
            closeStreams([block])
            changed(s, events)
            return [:]

        case "session.focus_block":
            let s = try session(p)
            let block = try pane(p).id
            guard let w = s.window(containing: block) else { throw SampleWire.Failure.notFound("block \(block)") }
            w.focused = block
            if w.zoomed != block { w.zoomed = nil }
            var events: [(String, JSONObject)] = []
            if s.active != w.id {
                s.active = w.id
                events.append(("active_window_changed", ["window_id": w.id]))
            }
            changed(s, events)
            return [:]

        case "session.zoom_block":
            let s = try session(p)
            let block = try pane(p).id
            guard let w = s.window(containing: block) else { throw SampleWire.Failure.notFound("block \(block)") }
            let on = p.bool("zoom") ?? (w.zoomed != block)
            w.zoomed = on ? block : nil
            if on { w.focused = block }
            changed(s)
            return [:]

        case "session.resize_pane":
            let s = try session(p)
            guard let before = p.str("before_block_id"), let after = p.str("after_block_id"),
                  let w = s.window(containing: before),
                  let l = w.layout?.resizing(direction: p.str("direction") ?? "horizontal", before: before, after: after,
                                             ratio: min(max(p.dbl("ratio") ?? 0.5, 0.05), 0.95)) else {
                throw SampleWire.Failure.badRequest("no split between those panes")
            }
            w.layout = l
            changed(s)
            return [:]

        case "session.swap_blocks":
            let s = try session(p)
            let a = try pane(p).id, b = try pane(p, "other_block_id").id
            guard s.window(containing: a) != nil, s.window(containing: b) != nil else { throw SampleWire.Failure.notFound("block") }
            for w in s.windows {
                w.layout = w.layout?.swapping(a, b)
                if w.focused == a { w.focused = b } else if w.focused == b { w.focused = a }
            }
            changed(s)
            return [:]

        case "session.move_block":
            let s = try session(p)
            let block = try pane(p).id, anchor = try pane(p, "anchor_block_id").id
            guard block != anchor, let from = s.window(containing: block), let to = s.window(containing: anchor) else {
                throw SampleWire.Failure.badRequest("can't move a pane beside itself")
            }
            var events: [(String, JSONObject)] = []
            let left = from.layout?.removing(block)
            if let left {
                from.layout = left
                if from.focused == block { from.focused = left.leaves.first }
            } else {
                events += removeWindow(from, from: s)
            }
            to.layout = to.layout?.inserting(block, at: anchor, direction: p.str("direction") ?? "horizontal",
                                             before: p.str("side") == "before",
                                             ratio: min(max(p.dbl("ratio") ?? 0.5, 0.05), 0.95), splitID: id("split"))
            to.zoomed = nil
            changed(s, events)
            return [:]

        case "session.move_window":
            let s = try session(p)
            let w = try window(s, p)
            s.windows.removeAll { $0 === w }
            let at = p.str("before_window_id").flatMap { b in s.windows.firstIndex { $0.id == b } } ?? s.windows.count
            s.windows.insert(w, at: at)
            changed(s)
            return ["revision": s.revision]

        case "session.transfer_window":
            let s = try session(p)
            let w = try window(s, p)
            let to = try session(p, "to_session_id")
            guard to !== s else { throw SampleWire.Failure.badRequest("the tab is in that session already") }
            var events = w.blocks.map { ("block_closed", ["block_id": $0] as JSONObject) }
            // The panes go on as they were: their streams stay open (`TerminalStream.moved(to:)`).
            events += removeWindow(w, from: s)
            let at = p.str("before_window_id").flatMap { b in to.windows.firstIndex { $0.id == b } } ?? to.windows.count
            to.windows.insert(w, at: at)
            var arrived = w.blocks.map { ("block_created", ["block_id": $0] as JSONObject) }
            arrived.append(("window_created", ["window_id": w.id]))
            if p.bool("focus") == true || to.active == nil {
                to.active = w.id
                arrived.append(("active_window_changed", ["window_id": w.id]))
            }
            changed(s, events)
            changed(to, arrived)
            return ["revision": s.revision, "to_revision": to.revision]

        default:
            throw SampleWire.Failure.methodNotFound(method)
        }
    }

    /// Takes `w` out of `s`; the tab after it becomes active, else the one before.
    private func removeWindow(_ w: Window, from s: Session) -> [(String, JSONObject)] {
        guard let i = s.windows.firstIndex(where: { $0 === w }) else { return [] }
        s.windows.remove(at: i)
        var events: [(String, JSONObject)] = [("window_closed", ["window_id": w.id])]
        if s.active == w.id {
            s.active = s.windows.isEmpty ? nil : s.windows[min(i, s.windows.count - 1)].id
            if let a = s.active { events.append(("active_window_changed", ["window_id": a])) }
        }
        return events
    }

    private func closeStreams(_ blocks: [String]) {
        for b in blocks { panes[b]?.closeStreams(code: 4000) }
    }

    // MARK: Undo Close

    private func remember(_ item: Closed) {
        closed.removeAll { Date().timeIntervalSince($0.at) > Self.undoLife }
        closed.append((item, Date()))
    }

    private func undoClose() throws -> JSONObject {
        closed.removeAll { Date().timeIntervalSince($0.at) > Self.undoLife }
        guard let last = closed.popLast() else { throw SampleWire.Failure.notFound("nothing to undo") }
        switch last.item {
        case .session(let s, let index):
            sessions.insert(s, at: min(index, sessions.count))
            revisions += 1
            s.revision = revisions
            emit(SampleWire.top("session_created", ["session": ["session_id": s.id, "label": s.label] as JSONObject]))
            return ["session_id": s.id]
        case .window(let sid, let w, let index):
            guard let s = sessions.first(where: { $0.id == sid }) else { throw SampleWire.Failure.notFound("session \(sid)") }
            s.windows.insert(w, at: min(index, s.windows.count))
            s.active = w.id
            var events = w.blocks.map { ("block_created", ["block_id": $0] as JSONObject) }
            events += [("window_created", ["window_id": w.id]), ("active_window_changed", ["window_id": w.id])]
            changed(s, events)
            return ["session_id": s.id, "window_id": w.id]
        case .block(let sid, let wid, let block, let layout):
            guard let s = sessions.first(where: { $0.id == sid }) else { throw SampleWire.Failure.notFound("session \(sid)") }
            let w: Window
            if let found = s.window(wid) {
                w = found
                let others = layout.leaves.filter { $0 != block }
                if w.blocks == others {
                    w.layout = layout
                } else if let anchor = w.blocks.last {
                    w.layout = w.layout?.inserting(block, at: anchor, direction: "horizontal", before: false, ratio: 0.5, splitID: id("split"))
                }
            } else {
                w = Window(id: wid, label: "", layout: .leaf(block))
                s.windows.append(w)
            }
            w.focused = block
            s.active = w.id
            changed(s, [("block_created", ["block_id": block]), ("active_window_changed", ["window_id": w.id])])
            return ["session_id": s.id, "window_id": w.id, "block_id": block]
        }
    }
}
