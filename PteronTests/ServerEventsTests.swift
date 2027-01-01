import Foundation
import GlanceModel
import XCTest
import RexKit
@testable import Pteron

/// `ServerConnection` against a Rex server in this process (`FakeRexServer`), played at the API
/// revisions the app meets: what it reads when it connects, what it reads again for a dropped
/// event, how it answers a prompt, and what a refused connection shows.
@MainActor
final class ServerEventsTests: XCTestCase {
    nonisolated static let terminal = "com.superlogical.terminal"

    /// One fake server and the connection to it.
    @MainActor
    final class Rig {
        let fake: FakeRexServer
        let server: ServerConnection
        let model: AppModel
        /// What `session.list` and the bootstrap name; the fake reads it on its own queue.
        private let listed = Listed()

        final class Listed: @unchecked Sendable {
            // `@unchecked`: `ids` is only touched under `lock`.
            private let lock = NSLock()
            private var ids = ["session:1", "session:2"]
            private var process = "instance-1"
            private var file: String?
            /// The hash of the configuration file the bootstrap names; nil names no file.
            var configHash: String? {
                get { lock.withLock { file } }
                set { lock.withLock { file = newValue } }
            }
            private var more: [String] = []
            private var failing: Set<String> = []
            private var records: [String: [JSONObject]] = [:]
            private var others: [JSONObject] = []
            /// Whole blocks added to session 1's view: another creator's, for one.
            var otherBlocks: [JSONObject] {
                get { lock.withLock { others } }
                set { lock.withLock { others = newValue } }
            }
            /// A block's own status records, in place of the usual one.
            func status(_ block: String) -> [JSONObject]? { lock.withLock { records[block] } }
            func setStatus(_ block: String, _ value: [JSONObject]?) { lock.withLock { records[block] = value } }
            /// Blocks whose status read fails.
            var failStatus: Set<String> {
                get { lock.withLock { failing } }
                set { lock.withLock { failing = newValue } }
            }
            private var failingOnce: Set<String> = []
            func failStatusOnce(_ block: String) { lock.withLock { _ = failingOnce.insert(block) } }
            /// Whether the read that came now fails.
            func failsStatus(_ block: String) -> Bool {
                lock.withLock { failingOnce.remove(block) != nil || failing.contains(block) }
            }
            private var refused = false
            /// The bootstrap answers with an error.
            var refusesSync: Bool {
                get { lock.withLock { refused } }
                set { lock.withLock { refused = newValue } }
            }
            private var attaches: [String: FakeRexServer.Reply] = [:]
            /// What a session's attach gets in place of its view.
            func attachReply(_ session: String) -> FakeRexServer.Reply? { lock.withLock { attaches[session] } }
            func setAttach(_ session: String, _ reply: FakeRexServer.Reply?) { lock.withLock { attaches[session] = reply } }
            private var named = false
            /// Whether the bootstrap attaches the sessions it is given, as a real server does.
            var attachesNamed: Bool {
                get { lock.withLock { named } }
                set { lock.withLock { named = newValue } }
            }
            private var moreTabs: [String] = []
            /// Tabs of one pane beside session 1's first, by number; a close takes them away.
            var tabs: [String] {
                get { lock.withLock { moreTabs } }
                set { lock.withLock { moreTabs = newValue } }
            }
            func closeTab(_ id: String) { lock.withLock { moreTabs.removeAll { "window:\($0)" == id } } }
            /// Blocks added to session 1's view, newest last.
            var extra: [String] {
                get { lock.withLock { more } }
                set { lock.withLock { more = newValue } }
            }
            var value: [String] {
                get { lock.withLock { ids } }
                set { lock.withLock { ids = newValue } }
            }
            var instance: String {
                get { lock.withLock { process } }
                set { lock.withLock { process = newValue } }
            }
        }

        init(revision: Int?, serverRevision: Int? = nil, creators: FakeRexServer.Reply? = nil, lock: AppLock? = nil) async throws {
            fake = try FakeRexServer(revision: revision, serverRevision: serverRevision ?? revision)
            let address = try await fake.start()
            let name = "ServerEventsTests-\(UUID().uuidString)"
            let d = UserDefaults(suiteName: name)!
            d.removePersistentDomain(forName: name)
            let prefs = Prefs(defaults: d)
            model = AppModel(prefs: prefs, connect: false, lock: lock)
            // A schedule with no jitter. The app's first retry falls anywhere from 0 to 1 s: near
            // 0 the connection is back before a test that dropped it sees it down. Here the
            // first retry comes after exactly 1 s.
            var policy = ReconnectPolicy()
            policy.fullJitterFirst = false
            policy.jitter = 0
            server = ServerConnection(config: ServerConfig(name: "Desk", url: address), prefs: prefs,
                                      notifier: model.notifier, deviceID: "a1b2c3d4",
                                      governor: ReconnectGovernor(policy: policy))
            script(creators: creators ?? .result(ServerEventsTests.creators()))
            on3G(false)
        }

        private func script(creators: FakeRexServer.Reply) {
            let listed = listed
            fake.onRequest { r in
                switch r.method {
                case "session.attach", "session.view":
                    let sid = r.payload.str("session_id") ?? ""
                    if r.method == "session.attach", let reply = listed.attachReply(sid) { return reply }
                    return .result(["view": ServerEventsTests.view(sid, extra: sid == "session:1" ? listed.extra : [],
                                                                           others: sid == "session:1" ? listed.otherBlocks : [],
                                                                           tabs: sid == "session:1" ? listed.tabs : [])])
                case "session.close_window":
                    listed.closeTab(r.payload.str("window_id") ?? "")
                    return nil
                case "session.bootstrap":
                    if listed.refusesSync { return .error(code: "internal", status: 500) }
                    var answer = ServerEventsTests.bootstrap(listed.value, instance: listed.instance, configHash: listed.configHash)
                    if listed.attachesNamed {
                        let known = listed.value
                        let named = (r.payload["attach_session_ids"] as? [String] ?? []).filter { known.contains($0) }
                        answer["attached_sessions"] = named.map { id -> JSONObject in
                            ["session": ["session_id": id, "label": "label \(id)"] as JSONObject,
                             "view": ServerEventsTests.view(id, extra: id == "session:1" ? listed.extra : [])]
                        }
                    }
                    return .result(answer)
                case "session.list":
                    return .result(["sessions": listed.value.map { ["session_id": $0, "label": "label \($0)"] }])
                case "\(ServerEventsTests.terminal).program_status":
                    let block = r.payload.str("block_id") ?? ""
                    if listed.failsStatus(block) { return .error(code: "internal", status: 500) }
                    return listed.status(block).map { .result(["records": $0]) }
                default:
                    return nil
                }
            }
            fake.reply("\(ServerEventsTests.terminal).program_status", ["records": [["id": "claude", "app": "claude", "state": "working"] as JSONObject]])
            fake.reply("\(ServerEventsTests.terminal).title", ["title": "zsh"])
            fake.reply("\(ServerEventsTests.terminal).process", ["foreground": ["name": "zsh"] as JSONObject])
            fake.reply("hosts.list", ["hosts": [["id": "host-a", "label": "desk", "endpoints": [String]()] as JSONObject]])
            fake.reply("server.version", ["platform": "darwin_arm64"])
            fake.reply("server.whoami", [:])
            fake.reply("client.keymap", ["bindings": [JSONObject](), "config": ["hash": "h", "instance_id": "instance-1"] as JSONObject])
            fake.reply("client.reply", [:])
            fake.reply("block_creator.list", creators)
        }

        func setSessions(_ ids: [String]) { listed.value = ids }
        /// The bootstrap attaches the sessions it is given and answers with their views.
        func attachNamed() { listed.attachesNamed = true }
        /// The bootstrap is refused from now on, or no longer.
        func refuseSyncs(_ refuse: Bool) { listed.refusesSync = refuse }
        /// A session's attach gets this in place of its view; nil gives it the view again.
        func setAttach(_ session: String, _ reply: FakeRexServer.Reply?) { listed.setAttach(session, reply) }
        /// Makes these blocks' status reads fail.
        func failStatus(_ blocks: Set<String>) { listed.failStatus = blocks }
        /// Makes this block's next status read fail, and no other.
        func failStatusOnce(_ block: String) { listed.failStatusOnce(block) }
        /// Gives a block these status records; nil gives it the usual one again.
        func setStatus(_ block: String, _ records: [JSONObject]?) { listed.setStatus(block, records) }
        /// Places another pane in session 1's first tab, in a newer view.
        func setViewExtra(_ block: String) { listed.extra.append(block) }
        /// Gives session 1 these tabs beside its first ("8" is `window:8` with `block:8`), and waits
        /// until the app shows them.
        func setTabs(_ tabs: [String]) async {
            listed.tabs = tabs
            server.refreshView("session:1")
            _ = await eventually { self.server.views["session:1"]?.windows.count == tabs.count + 1 }
        }
        /// Places a block of any creator there too.
        func setOther(_ block: JSONObject) { listed.otherBlocks.append(block) }
        /// The server process the next bootstrap names (`instance_id`).
        func setInstance(_ id: String) { listed.instance = id }
        /// The configuration file the next bootstrap names.
        func setConfigHash(_ hash: String?) { listed.configHash = hash }

        /// The phone is on 3G, or back on a quick Wi-Fi. How long a trip takes is told and not waited for, so a busy
        /// machine is no slow link.
        func on3G(_ on: Bool = true) {
            server.control.tripForTesting = on ? 0.2 : 0.02
            server.control.pathChanged(satisfied: true, expensive: on, interfaceChanged: false)
        }

        /// Connects and waits until the sync has made its last call. On a busy machine the first
        /// connection to the fake has gone unanswered, and the app's retry was in more than 15 s
        /// later. A test that went on without it sent its events to no one.
        func connect() async {
            server.start()
            await settle()
        }

        /// Waits for a sync to finish (the keymap is its last read, and the sync ends once its
        /// answer is in) and the creator list to land. The fake counts the keymap read when it
        /// is asked: a sync still waiting for that answer takes a sync asked of it meanwhile for
        /// one more after it, not one of its own.
        func settle(keymapLoads: Int = 1) async {
            _ = await eventually {
                self.fake.count("client.keymap") >= keymapLoads && self.server.synced && !self.server.syncing
                    && self.server.creatorsTask == nil
            }
        }

        func stop() {
            server.stop()
            fake.stop()
        }
    }

    nonisolated static func view(_ sid: String, extra: [String] = [], others: [JSONObject] = [],
                                 tabs: [String] = []) -> JSONObject {
        let n = sid.split(separator: ":").last.map(String.init) ?? "0"
        func block(_ id: String) -> JSONObject {
            ["block_id": id, "creator_name": terminal, "flavor": "\(terminal).shell", "host_id": "host-a", "label": "shell"]
        }
        return [
            "session_id": sid, "label": "label \(sid)", "revision": 3 + extra.count + others.count, "active_window_id": "window:\(n)",
            "windows": [[
                "window_id": "window:\(n)", "label": "tab", "focused_block_id": "block:\(n)a",
                "layers": [[
                    "kind": "tiled", "layer_id": "layer:\(n)", "bounds": [0, 0, 1, 1],
                    "blocks": [block("block:\(n)a"), block("block:\(n)b")] + extra.map(block) + others,
                    "layout": ["rect": [0, 0, 1, 1], "split": [
                        "split_id": "split:\(n)", "direction": "horizontal", "ratio": 0.5,
                        "before": ["block_id": "block:\(n)a", "rect": [0, 0, 0.5, 1]],
                        "after": ["block_id": "block:\(n)b", "rect": [0.5, 0, 0.5, 1]],
                    ] as JSONObject] as JSONObject,
                ] as JSONObject],
            ] as JSONObject] + tabs.map { t -> JSONObject in
                ["window_id": "window:\(t)", "label": "tab", "focused_block_id": "block:\(t)",
                 "layers": [["kind": "tiled", "layer_id": "layer:\(t)", "bounds": [0, 0, 1, 1],
                             "blocks": [block("block:\(t)")]] as JSONObject]]
            },
        ]
    }

    nonisolated static func bootstrap(_ sessions: [String], instance: String = "instance-1", configHash: String? = nil) -> JSONObject {
        var status: JSONObject = ["instance_id": instance, "host_id": "host-a", "tailscale": ["dns_name": "desk.example.ts.net"] as JSONObject]
        if let configHash { status["config"] = ["hash": configHash] as JSONObject }
        return ["client_id": "client:test", "server_status": status,
         "attach_all": ["sessions": sessions.map { ["session_id": $0, "label": "label \($0)"] }] as JSONObject]
    }

    nonisolated static func creators() -> JSONObject {
        ["creators": [[
            "name": terminal, "host_id": "host-a", "flavors": [["flavor": "\(terminal).shell"]],
            "api": ["events": ["bell": [:], "progress_report": [:]], "methods": ["write": [:], "list_dir": [:], "ports": [:]]],
        ] as JSONObject]]
    }

    /// Everything the screen is drawn from, as text.
    private func snapshot(_ s: ServerConnection) -> String {
        var lines = ["phase \(s.phase) synced \(s.synced) hosts \(s.hosts) hostName \(s.hostName ?? "-") platform \(s.platform ?? "-")"]
        for e in s.sessions {
            lines.append("session \(e.id) \(e.label)")
            guard let v = s.views[e.id] else { continue }
            for w in v.windows {
                lines.append("  window \(w.id) \(w.label) focus \(w.focusedBlockID ?? "-") order \(w.orderedBlockIDs) splits \(w.layout?.splits.map { "\($0.direction) \($0.ratio)" } ?? [])")
                for b in w.allBlocks {
                    let m = s.meta[b.id]
                    lines.append("    block \(b.id) \(b.label) title \(m?.title ?? "-") fg \(m?.foreground ?? "-") status \(m?.topStatus?.state ?? "-") agent \(m?.agentKind?.rawValue ?? "-")")
                }
            }
        }
        lines.append("agents \(s.currentAgentKeys().map { "\($0.blockID):\($0.state ?? "-")" })")
        return lines.joined(separator: "\n")
    }

    // MARK: A sync cut off

    /// The connection is lost while a sync reads the sessions: the screen stays as it was. The
    /// next connection's sync then takes away the session that really is gone.
    func testASyncCutOffByALostConnectionKeepsTheScreen() async throws {
        let rig = try await Rig(revision: 24)
        await rig.connect()
        XCTAssertEqual(Set(rig.server.views.keys), ["session:1", "session:2"])
        let before = snapshot(rig.server).components(separatedBy: "\n").dropFirst()
        // Session 1 answers, session 2 never does.
        rig.fake.onRequest { r in
            switch r.method {
            case "session.bootstrap": return .result(ServerEventsTests.bootstrap(["session:1", "session:2"]))
            case "session.attach":
                guard r.payload.str("session_id") == "session:1" else { return FakeRexServer.Reply.none }
                return .result(["view": ServerEventsTests.view("session:1")])
            default: return nil
            }
        }
        rig.fake.forget()
        let sync = Task { await rig.server.bootstrap() }
        let asked = await eventually { rig.fake.count("session.attach") == 2 }
        XCTAssertTrue(asked)
        // Session 1's answer is in before the connection goes.
        try await Task.sleep(for: .milliseconds(100))
        rig.fake.onRequest { r in
            switch r.method {
            case "session.bootstrap": return .result(ServerEventsTests.bootstrap(["session:1"]))
            case "session.attach", "session.view":
                return .result(["view": ServerEventsTests.view(r.payload.str("session_id") ?? "")])
            default: return nil
            }
        }
        rig.fake.dropAll()
        await sync.value
        XCTAssertEqual(Set(rig.server.views.keys), ["session:1", "session:2"], "the last screen stays")
        XCTAssertEqual(Array(snapshot(rig.server).components(separatedBy: "\n").dropFirst()), Array(before))
        let synced = await eventually { Set(rig.server.views.keys) == ["session:1"] }
        XCTAssertTrue(synced, "a session that is gone goes with the next full read")
        rig.stop()
    }

    // MARK: Revisions

    /// Servers at revisions 0, 13, 16 and 18, and one that answers `method_not_found` for
    /// everything newer than 13, give the same sessions, tabs, panes, statuses and agents.
    /// A close the person makes asks to be undoable from revision 20, in the field its revision
    /// knows (`undoable_for_secs` from 33, where `undoable` is ignored without an error), and Undo Close asks the
    /// server for the newest one; below 20 neither is sent.
    func testClosesAreUndoableFromRevision20() async throws {
        for revision in [13, 18, 19, 20, 24, 31, 32, 33, 46, 47, 69] {
            let rig = try await Rig(revision: revision)
            await rig.connect()
            for m in ["block.close", "session.close_window", "session.destroy"] { rig.fake.reply(m, [:]) }
            rig.fake.reply("client.undo_close", ["session_id": "session:1", "window_id": "window:1", "block_id": "block:1b"])
            let s = rig.server
            await s.closeBlock("session:1", "block:1b")
            await s.closeWindow("session:1", "window:1")
            await s.closeBlocks("session:1", ["block:1a"])
            await s.destroySession("session:2")
            let undoable = revision >= 20
            for m in ["block.close", "session.close_window", "session.destroy"] {
                let calls = rig.fake.calls(m)
                XCTAssertFalse(calls.isEmpty, "\(m) at \(revision)")
                XCTAssertTrue(calls.allSatisfy { ($0["undoable"] != nil) == (undoable && revision < 33) }, "\(m) at \(revision)")
                XCTAssertTrue(calls.allSatisfy { ($0.int("undoable_for_secs") == 60) == (revision >= 33) }, "\(m) at \(revision)")
            }
            XCTAssertEqual(s.canUndoClose, undoable, "revision \(revision)")
            if undoable {
                let place = await s.undoClose()
                XCTAssertEqual(place?.session, "session:1")
                XCTAssertEqual(place?.window, "window:1")
                XCTAssertEqual(place?.block, "block:1b")
                XCTAssertEqual(rig.fake.count("client.undo_close"), 1)
            }
            rig.stop()
        }
    }

    /// Undo on a notice brings back the close the notice names, or there is no notice.
    func testTheUndoNoticeStandsOnlyForTheNewestCloseTheServerKeeps() async throws {
        func rig(_ revision: Int = 33, pid: Int? = 7) async throws -> Rig {
            Notice.shared.dismiss()
            let rig = try await Rig(revision: revision)
            var fg: JSONObject = ["name": "zsh"]
            fg["pid"] = pid
            rig.fake.reply("\(Self.terminal).process", ["foreground": fg])
            for m in ["block.close", "session.close_window", "session.destroy"] { rig.fake.reply(m, [:]) }
            await rig.connect()
            return rig
        }
        func offered() -> String? { Notice.shared.actionTitle == "Undo" ? Notice.shared.message : nil }
        defer { Notice.shared.dismiss() }

        let one = try await rig()
        let s = one.server
        var asked: [CloseUndo.Token] = []
        s.undoAsked = { _, token in asked.append(token) }
        await s.closeBlock("session:1", "block:1b")
        XCTAssertEqual(offered(), "Pane closed.")
        Notice.shared.runAction()
        let first = try XCTUnwrap(asked.first)
        XCTAssertTrue(s.isNewestClose(first))
        await s.closeWindow("session:1", "window:1")
        XCTAssertEqual(offered(), "Tab closed.")
        XCTAssertFalse(s.isNewestClose(first), "an earlier close is not the one the server would undo")
        // The next close retires the notice before it leaves, and several closes offer nothing.
        await s.closeBlocks("session:1", ["block:1a", "block:1b"])
        XCTAssertNil(offered())
        await one.setTabs(["8", "9"])
        let tabs = ["window:8", "window:9"]
        await s.closeWindows("session:1", tabs, asked: s.closeQuestion("session:1", .tabs(tabs, keeping: "window:1"), says: .several(2, agent: true)))
        XCTAssertNil(offered())
        XCTAssertEqual(one.fake.count("session.close_window"), 3)
        // One other tab or pane is a single close.
        await s.closeBlocks("session:1", ["block:1b"])
        XCTAssertEqual(offered(), "Pane closed.")
        // The server frees the pane: an undo would bring back an older close.
        s.handle(event: ["type": "session_event", "payload": ["session_id": "session:1", "event": [
            "type": "block_closed", "payload": ["block_id": "block:1b"] as JSONObject] as JSONObject] as JSONObject])
        XCTAssertNil(offered())
        await s.destroySession("session:2")
        XCTAssertEqual(offered(), "Session closed.")
        // Undo Close by key or palette takes the notice with it.
        one.fake.reply("client.undo_close", .error(code: "not_found", status: 404))
        _ = await s.undoClose()
        XCTAssertNil(offered())
        await s.closeWindow("session:1", "window:1")
        XCTAssertEqual(offered(), "Tab closed.")
        one.stop()
        XCTAssertNil(offered(), "another connection has closes of its own")

        // Two computers say the same: the first one's end leaves the other's notice.
        let a = try await rig(), b = try await rig()
        await a.server.closeWindow("session:1", "window:1")
        await b.server.closeWindow("session:1", "window:1")
        a.stop()
        XCTAssertEqual(offered(), "Tab closed.")
        b.stop()
        XCTAssertNil(offered())

        // A server that can't undo, a pane not known to have started, a close that was refused.
        for (revision, pid) in [(19, 7), (33, nil)] as [(Int, Int?)] {
            let r = try await rig(revision, pid: pid)
            await r.server.closeBlock("session:1", "block:1b")
            await r.server.closeWindow("session:1", "window:1")
            await r.server.destroySession("session:2")
            XCTAssertNil(offered(), "revision \(revision)")
            r.stop()
        }
        let refused = try await rig()
        refused.fake.reply("block.close", .error(code: "internal", status: 500))
        await refused.server.closeBlock("session:1", "block:1b")
        XCTAssertNil(offered())
        refused.stop()
    }

    func testEveryServerRevisionGivesTheSameModel() async throws {
        var baseline: String?
        var baselineMethods: Set<String>?
        let cases: [(String, Int?, FakeRexServer.Reply?)] = [
            ("13", 13, nil), ("0", nil, nil), ("16", 16, nil), ("18", 18, nil), ("19", 19, nil), ("24", 24, nil), ("31", 31, nil), ("40", 40, nil), ("47", 47, nil), ("69", 69, nil),
            ("18 without the creator list", 18, .error(code: "method_not_found", status: 404)),
            ("0 answering not_found", nil, .error(code: "not_found", status: 404)),
        ]
        for (name, revision, creators) in cases {
            let rig = try await Rig(revision: revision, creators: creators)
            await rig.connect()
            XCTAssertEqual(rig.server.phase, .online, name)
            XCTAssertEqual(rig.server.capabilities.revision, revision ?? 0, name)
            XCTAssertEqual(rig.fake.lastHello?.int("api_revision"), RexControl.apiRevision)
            XCTAssertNil(rig.fake.lastHello?["api_min_revision"])
            let snap = snapshot(rig.server)
            let methods = Set(rig.fake.requests.map(\.method))
            if let baseline {
                XCTAssertEqual(snap, baseline, "revision \(name) must show what revision 13 shows")
                XCTAssertEqual(methods, baselineMethods, "revision \(name) must make the calls revision 13 makes")
            } else {
                baseline = snap
                baselineMethods = methods
                XCTAssertTrue(snap.contains("status working agent claude"), snap)
                XCTAssertTrue(snap.contains("order [\"block:1a\", \"block:1b\"]"), snap)
            }
            XCTAssertNil(rig.server.lastError, name)
            rig.stop()
        }
    }

    /// A program that exited while the phone was away: no event says so, the read does.
    func testAProgramThatExitedWhileAwayIsKnownFromTheRead() async throws {
        let rig = try await Rig(revision: 47)
        rig.fake.reply("\(Self.terminal).process", ["last_exit": ["exit_code": 0] as JSONObject])
        await rig.connect()
        XCTAssertEqual(rig.server.meta["block:1a"]?.exited, true)
        let key = rig.server.currentAgentKeys().first { $0.blockID == "block:1a" }
        XCTAssertEqual(key?.state, "working")
        XCTAssertEqual(key?.exited, true)
        rig.stop()
    }

    // MARK: Panes of other creators

    private nonisolated static func viewer(ui: [String]?) -> JSONObject {
        var b: JSONObject = ["block_id": "block:v", "creator_name": "com.superlogical.viewer",
                             "flavor": "com.superlogical.viewer.file", "host_id": "host-a", "label": "File"]
        if let ui { b["ui"] = ui }
        return b
    }

    /// Rex's file viewer is drawn as a terminal at every revision, by `ui` from 47 and by its
    /// flavor below, and no call to it names a terminal method in full, which it refuses.
    func testAFileViewerIsDrawnAndCalledByShortNames() async throws {
        for (revision, ui) in [(24, nil), (31, nil), (40, nil), (47, ["terminal"]), (69, ["terminal"])] as [(Int, [String]?)] {
            let rig = try await Rig(revision: revision)
            rig.setOther(Self.viewer(ui: ui))
            rig.setOther(["block_id": "block:o", "creator_name": "com.superlogical.onboarding",
                          "flavor": "com.superlogical.onboarding.onboarding", "host_id": "host-a", "label": "Welcome"])
            // A title that would be an agent's in a shell.
            rig.fake.reply("block.method", ["title": "claude", "content": "text"])
            await rig.connect()
            let s = rig.server
            let viewer = try XCTUnwrap(s.blockInfo(session: "session:1", block: "block:v"))
            let onboarding = try XCTUnwrap(s.blockInfo(session: "session:1", block: "block:o"))
            XCTAssertTrue(s.drawsAsTerminal(viewer), "revision \(revision)")
            XCTAssertFalse(s.drawsAsTerminal(onboarding), "revision \(revision)")
            XCTAssertEqual(s.meta["block:v"]?.title, "claude")
            XCTAssertNil(s.meta["block:v"]?.agentKind, "a file viewer is no agent, whatever its title")
            XCTAssertFalse(s.currentAgentKeys().contains { $0.blockID == "block:v" })
            XCTAssertTrue(s.sharesAllOutput(session: "session:1", block: "block:v"))
            XCTAssertFalse(s.sharesAllOutput(session: "session:1", block: "block:o"))

            _ = try await s.paneCall("\(Self.terminal).write", session: "session:1", block: "block:v", args: ["data": "j"])
            _ = await s.preview("session:1", "block:v")
            let none = await s.preview("session:1", "block:o")
            XCTAssertNil(none)
            await s.clear("session:1", "block:v")
            // No program of a viewer's reaches the agents, whatever an event says.
            rig.fake.send(session: "session:1", event: "block_event",
                          ["block_id": "block:v", "creator_name": "com.superlogical.viewer", "name": "process_changed",
                           "payload": ["foreground": ["name": "claude"] as JSONObject] as JSONObject])
            rig.fake.send(session: "session:1", event: "block_event",
                          ["block_id": "block:v", "creator_name": "com.superlogical.viewer", "name": "title_changed",
                           "payload": ["title": "b.txt"] as JSONObject])
            let titled = await eventually { s.currentMeta("block:v")?.title == "b.txt" }
            XCTAssertTrue(titled)
            XCTAssertNil(s.currentMeta("block:v")?.foreground)

            // A method the viewer turns out to lack hides its own rows only.
            s.capabilities.record(method: ServerConnection.outputProbe(OutputReader.format, viewer), host: "host-a", .absent,
                                  serial: s.connectionSerial)
            XCTAssertFalse(s.sharesAllOutput(session: "session:1", block: "block:v"))
            XCTAssertNil(s.capabilities.probe(method: OutputReader.format, host: "host-a"), "the shells' own slot is untouched")

            let named = rig.fake.requests.filter { ["block:v", "block:o"].contains($0.payload.str("block_id") ?? "") }
            XCTAssertEqual(Set(named.map(\.method)), ["block.method"], "revision \(revision)")
            XCTAssertEqual(Set(named.compactMap { $0.payload.str("method") }), ["title", "write", "format"])
            XCTAssertFalse(named.contains { $0.payload.str("block_id") == "block:o" }, "nothing is asked of what isn't drawn")
            rig.stop()
        }
    }

    /// From 47 `ui` decides: a plugin's pane that says terminal is one, and a pane that says
    /// something else, or nothing, is not, whatever its flavor.
    func testUIDecidesFromRevision47() async throws {
        let rig = try await Rig(revision: 47)
        rig.setOther(Self.viewer(ui: nil))
        rig.setOther(["block_id": "block:p", "creator_name": "example.demo", "flavor": "example.demo.counter",
                      "host_id": "host-a", "label": "Counter", "ui": ["terminal"]])
        rig.fake.reply("block.method", ["title": "Counter"])
        await rig.connect()
        let s = rig.server
        XCTAssertFalse(s.drawsAsTerminal(try XCTUnwrap(s.blockInfo(session: "session:1", block: "block:v"))))
        XCTAssertTrue(s.drawsAsTerminal(try XCTUnwrap(s.blockInfo(session: "session:1", block: "block:p"))))
        XCTAssertEqual(rig.fake.calls("block.method").compactMap { $0.str("block_id") }, ["block:p"])
        rig.stop()
    }

    // MARK: Capabilities

    /// `agentsCurrent` is what a "Jump to Waiting" link waits for: true once the states have
    /// been read, false again while a trip to the background or a resync leaves them unknown.
    func testAgentStatesAreCurrentOnlyAfterAFullRead() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        XCTAssertFalse(rig.server.agentsCurrent)
        await rig.connect()
        XCTAssertTrue(rig.server.agentsCurrent)
        XCTAssertEqual(rig.server.currentAgentKeys().first?.state, "working")

        rig.server.enteredBackground()
        XCTAssertFalse(rig.server.agentsCurrent)
        rig.server.resume(fromBackground: true)
        XCTAssertFalse(rig.server.agentsCurrent)
        await rig.settle(keymapLoads: 2)
        XCTAssertTrue(rig.server.agentsCurrent)

        rig.server.scheduleResync(after: 0)
        XCTAssertFalse(rig.server.agentsCurrent)
        await rig.settle(keymapLoads: 3)
        XCTAssertTrue(rig.server.agentsCurrent)

        rig.server.stop()
        XCTAssertFalse(rig.server.agentsCurrent)
    }

    /// A sync that reads what is known already tells no reader of the sessions or the views, and
    /// one that reads something new does.
    func testASyncThatChangesNothingRedrawsNothing() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        let s = rig.server
        final class Told: @unchecked Sendable { var count = 0 }   // Only the main actor changes what is observed.
        func watch() -> Told {
            let told = Told()
            withObservationTracking { _ = (s.sessions, s.views) } onChange: { told.count += 1 }
            return told
        }
        let quiet = watch()
        rig.fake.forget()
        s.scheduleResync(after: 0)
        await rig.settle()
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 1)
        XCTAssertEqual(quiet.count, 0)

        let changed = watch()
        rig.setSessions(["session:1"])
        rig.fake.forget()
        s.scheduleResync(after: 0)
        await rig.settle()
        XCTAssertEqual(changed.count, 1)
        XCTAssertEqual(s.sessions.map(\.id), ["session:1"])
    }

    // MARK: Return to the front (`ReturnRead`)

    /// Control Center over a live connection: nothing is read again, and events go on.
    func testAGlanceAwayReadsNothingAgain() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        let before = snapshot(rig.server)
        rig.fake.forget()
        rig.server.resume()
        await quiet()
        XCTAssertEqual(rig.fake.requests.map(\.method), [])
        XCTAssertTrue(rig.server.agentsCurrent)
        XCTAssertEqual(snapshot(rig.server), before)
        rig.fake.send(session: "session:2", event: "session_label_changed", ["label": "renamed"])
        let heard = await eventually { rig.server.views["session:2"]?.label == "renamed" }
        XCTAssertTrue(heard)
    }

    /// A file viewer and a plugin's pane are read whole like a shell, with a title that a plugin
    /// doesn't serve or an event that beat a sync: neither makes the return read again, and a
    /// sync that finds them unchanged redraws nothing.
    func testAGlanceAwayReadsNothingAgainWithOtherCreatorsPanes() async throws {
        for reply in [.result(["title": "a.txt"]), .error(code: "method_not_found", status: 404)] as [FakeRexServer.Reply] {
            let rig = try await Rig(revision: 47)
            defer { rig.stop() }
            rig.setOther(Self.viewer(ui: ["terminal"]))
            rig.fake.reply("block.method", reply)
            await rig.connect()
            let s = rig.server
            XCTAssertNotNil(s.meta["block:v"])
            XCTAssertEqual(s.meta["block:v"]?.isShell, false)

            final class Told: @unchecked Sendable { var count = 0 }   // Only the main actor changes what is observed.
            let told = Told()
            withObservationTracking { _ = (s.sessions, s.views) } onChange: { told.count += 1 }
            rig.fake.forget()
            s.scheduleResync(after: 0)
            // A sync with the fake is shorter than `eventually`'s step.
            let end = Date().addingTimeInterval(10)
            while !s.syncing, Date() < end { await Task.yield() }
            XCTAssertTrue(s.syncing)
            s.handleBlockEvent(sessionID: "session:1", [
                "block_id": "block:v", "creator_name": "com.superlogical.viewer", "name": "title_changed",
                "payload": ["title": "b.txt"] as JSONObject])
            await rig.settle()
            XCTAssertEqual(rig.fake.count("session.bootstrap"), 1)
            XCTAssertEqual(told.count, 0)
            XCTAssertNil(s.currentMeta("block:v")?.agentKind)

            rig.fake.forget()
            s.resume()
            await quiet()
            XCTAssertEqual(rig.fake.requests.map(\.method), [])
            XCTAssertTrue(s.agentsCurrent)
        }
    }

    /// In the background but never suspended: the pong settles it, with no read.
    func testAReturnWithoutSuspensionReadsNothingOnceTheConnectionAnswers() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        rig.server.enteredBackground()
        rig.server.resume(fromBackground: true, suspended: .milliseconds(500))
        XCTAssertFalse(rig.server.agentsCurrent, "not before the connection answered")
        let current = await eventually { rig.server.agentsCurrent }
        XCTAssertTrue(current)
        await quiet()
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 0)
        XCTAssertEqual(rig.fake.count("session.attach"), 0)
    }

    /// An event that came just before the pong is in what the pong calls current.
    func testAReturnCountsAnEventThatWaitsForItsTurn() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.server.enteredBackground()
        rig.server.resume(fromBackground: true, suspended: .zero)
        rig.server.handleBlockEvent(sessionID: "session:2", [
            "block_id": "block:2b", "name": "program_status_changed",
            "payload": ["id": "claude", "record": ["id": "claude", "app": "claude", "state": "done"] as JSONObject] as JSONObject,
        ])
        var states: [String?]?
        rig.server.agentsKnown = { [weak s = rig.server] in
            if states == nil { states = s?.agentKeys.filter { $0.blockID == "block:2b" }.map(\.state) }
        }
        let current = await eventually { rig.server.agentsCurrent }
        XCTAssertTrue(current)
        XCTAssertEqual(states, ["done"])
    }

    /// An event asked for a view that isn't in when the pong comes: the return reads everything.
    func testAReturnWithAnEventsReadStillOutReadsAgain() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        rig.fake.delay("session.view", seconds: 1)
        rig.server.enteredBackground()
        rig.server.refreshView("session:2")
        rig.server.resume(fromBackground: true, suspended: .zero)
        XCTAssertFalse(rig.server.agentsCurrent)
        await rig.settle()
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 1)
    }

    /// A read a sync makes without waiting on it failed: the next return asks again.
    func testAFailedTitleOrKeymapReadIsAskedForAgain() async throws {
        for method in ["\(Self.terminal).title", "\(Self.terminal).process", "client.keymap", "server.whoami"] {
            let rig = try await Rig(revision: 18)
            defer { rig.stop() }
            rig.fake.reply(method, .error(code: "internal", status: 500))
            await rig.connect()
            rig.fake.forget()
            rig.server.resume()
            await rig.settle()
            XCTAssertEqual(rig.fake.count("session.bootstrap"), 1, method)
        }
    }

    /// A suspended app, a failed read or an event gap: the return reads everything.
    func testAReturnInDoubtReadsAgain() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()

        rig.fake.forget()
        rig.server.enteredBackground()
        rig.server.resume(fromBackground: true, suspended: .seconds(20))
        await rig.settle()
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 1, "suspended")

        // A sync that could not read one pane's statuses, then a glance away.
        rig.failStatus(["block:2a"])
        rig.fake.forget()
        rig.server.scheduleResync(after: 0)
        await rig.settle()
        rig.failStatus([])
        rig.fake.forget()
        rig.server.resume()
        await rig.settle()
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 1, "a read had failed")

        // A gap asks for a sync a moment later; the return doesn't take the old read's word.
        rig.fake.forget()
        rig.server.receive(seq: rig.server.lastSeq + 1, event: ["type": "nothing"])
        rig.server.receive(seq: rig.server.lastSeq + 5, event: ["type": "nothing"])
        rig.server.resume()
        await rig.settle()
        XCTAssertGreaterThanOrEqual(rig.fake.count("session.bootstrap"), 1, "a gap")
    }

    /// The connection went while the app was away: the new one reads, and the old one's proof
    /// counts for nothing.
    func testAReturnToADroppedConnectionReadsOnTheNewOne() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        rig.server.enteredBackground()
        rig.fake.dropAll()
        rig.server.resume(fromBackground: true, suspended: .zero)
        let again = await eventually { rig.server.connectionSerial == 2 }
        XCTAssertTrue(again)
        await rig.settle()
        XCTAssertGreaterThanOrEqual(rig.fake.count("session.bootstrap"), 1)
        XCTAssertTrue(rig.server.agentsCurrent)
    }

    /// After a reconnect, a pane whose status read fails keeps its old status in `meta`, but the
    /// pickers don't show it until its statuses are known again: a read that answers or a live
    /// event. A read that fails while the states are loaded hides nothing, and a pane that
    /// closed leaves the set.
    func testAPaneWhoseStatusWasntReadAfterAReconnectShowsNoState() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        func shown() -> [String: SessionState]? { SessionState.shown(s) }
        await rig.connect()
        XCTAssertTrue(s.statesLoaded && s.unreadStates.isEmpty)
        XCTAssertEqual(shown()?["session:2"]?.top, "working")

        // Reconnect with session 2's panes unreadable: their old "working" stays in meta.
        rig.failStatus(["block:2a", "block:2b"])
        rig.fake.dropAll()
        _ = await eventually { s.connectionSerial == 2 }
        await rig.settle(keymapLoads: 2)
        _ = await eventually { s.statesLoaded }
        XCTAssertTrue(s.statesLoaded, snapshot(s))
        XCTAssertEqual(s.unreadStates, ["block:2a", "block:2b"])
        XCTAssertEqual(s.meta["block:2a"]?.topStatus?.state, "working", "meta keeps it: nothing else guesses")
        XCTAssertNil(shown()?["session:2"], "not shown as fresh")
        XCTAssertEqual(shown()?["session:1"]?.top, "working", "the panes that were read show")

        // A later read that answers shows that pane again.
        rig.failStatus(["block:2b"])
        s.scheduleResync(after: 0)
        await rig.settle(keymapLoads: 3)
        XCTAssertEqual(s.unreadStates, ["block:2b"], "a failure while loaded adds nothing; the answer removes 2a")
        XCTAssertEqual(shown()?["session:2"]?.top, "working")

        // A live status event asks for the other's read, which answers now.
        rig.failStatus([])
        rig.setStatus("block:2b", [["id": "claude", "app": "claude", "state": "blocked", "kind": "question"]])
        rig.fake.send(session: "session:2", event: "block_event", [
            "block_id": "block:2b", "name": "program_status_changed",
            "payload": ["id": "claude", "record": ["id": "claude", "app": "claude", "state": "blocked", "kind": "question"] as JSONObject] as JSONObject,
        ])
        let heard = await eventually { s.unreadStates.isEmpty }
        XCTAssertTrue(heard, snapshot(s))
        XCTAssertEqual(shown()?["session:2"], SessionState(top: "blocked", waiting: 1, why: "question"))
        rig.setStatus("block:2b", nil)

        // Failing in a resync on the same connection: still shown.
        rig.failStatus(["block:1a"])
        s.scheduleResync(after: 0)
        await rig.settle(keymapLoads: 4)
        XCTAssertTrue(s.unreadStates.isEmpty)
        XCTAssertEqual(shown()?["session:1"]?.top, "working")

        // A pane that closed leaves the set at the next sync.
        rig.failStatus(["block:2a"])
        rig.fake.dropAll()
        _ = await eventually { s.connectionSerial == 3 }
        await rig.settle(keymapLoads: 5)
        _ = await eventually { s.statesLoaded }
        XCTAssertEqual(s.unreadStates, ["block:2a"])
        rig.setSessions(["session:1"])
        s.scheduleResync(after: 0)
        await rig.settle(keymapLoads: 6)
        XCTAssertTrue(s.unreadStates.isEmpty, "session 2 is gone")
    }

    /// Which agent is in front is known only from a read, or an event, of this connection: what
    /// `meta` holds from before may be an agent that ended (`agentInFront`).
    func testTheAgentInFrontIsUnknownUntilItIsReadOnThisConnection() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        func process(_ name: String) -> JSONObject { ["foreground": ["name": name, "pid": 7] as JSONObject] }
        func event(_ name: String, _ payload: JSONObject) {
            s.handleBlockEvent(sessionID: "session:1", ["block_id": "block:1a", "name": name, "payload": payload])
        }
        rig.fake.reply("\(Self.terminal).process", process("claude"))
        await rig.connect()
        XCTAssertEqual(s.agentInFront("block:1a")?.program.pid, 7, snapshot(s))

        // Away, it may have ended: its program can't be read now.
        rig.fake.reply("\(Self.terminal).process", .error(code: "internal", status: 500))
        rig.fake.dropAll()
        _ = await eventually { s.connectionSerial == 2 }
        XCTAssertNil(s.agentInFront("block:1a"), "before the read")
        await rig.settle(keymapLoads: 2)
        _ = await eventually { s.agentsCurrent }
        XCTAssertTrue(s.programsKnown && s.agentsCurrent, snapshot(s))
        XCTAssertEqual(s.meta["block:1a"]?.foreground, "claude", "meta keeps it")
        XCTAssertNil(s.agentInFront("block:1a"))
        event("process_changed", process("claude"))
        XCTAssertNotNil(s.agentInFront("block:1a"), "heard")
        XCTAssertNil(s.agentInFront("block:1b"))

        // A read of the same connection that fails takes it away again, for that pane.
        rig.fake.reply("\(Self.terminal).process", process("claude"))
        rig.failStatus(["block:1a"])
        s.scheduleResync(after: 0)
        XCTAssertNil(s.agentInFront("block:1a"), "something may have been missed")
        await rig.settle(keymapLoads: 3)
        _ = await eventually { s.agentsCurrent }
        XCTAssertNil(s.agentInFront("block:1a"))
        XCTAssertNotNil(s.agentInFront("block:1b"))
        rig.failStatus([])
        s.scheduleResync(after: 0)
        await rig.settle(keymapLoads: 4)
        _ = await eventually { s.agentsCurrent }
        XCTAssertNotNil(s.agentInFront("block:1a"))

        // The newest word counts, before the screen shows it.
        event("program_status_changed", ["id": "claude", "record": ["id": "claude", "app": "claude", "state": "blocked", "kind": "auth"] as JSONObject])
        XCTAssertNil(s.agentInFront("block:1a"))
        event("program_status_changed", ["id": "claude", "record": ["id": "claude", "app": "claude", "state": "working"] as JSONObject])
        XCTAssertNotNil(s.agentInFront("block:1a"))
        event("process_changed", process("zsh"))
        XCTAssertNil(s.agentInFront("block:1a"))
    }

    /// Predicted echo goes by the newest report: Claude Code is gone though the pane's row still
    /// says it runs.
    func testAProgramThatEndedGetsNoGuessBeforeItsRowSaysSo() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        rig.fake.reply("\(Self.terminal).process", ["foreground": ["name": "claude", "pid": 7] as JSONObject])
        await rig.connect()
        func place() -> EchoPlace? {
            let c = s.echoContext("block:1a")
            return EchoHostConditions(agent: c.agent, agentInFront: c.inFront, foreground: c.foreground).place
        }
        XCTAssertEqual(place(), .field(.claude), snapshot(s))
        s.handleBlockEvent(sessionID: "session:1", ["block_id": "block:1a", "name": "process_changed",
                                                    "payload": ["foreground": ["name": "zsh", "pid": 3] as JSONObject] as JSONObject])
        XCTAssertEqual(s.meta["block:1a"]?.foreground, "claude", "the row waits")
        XCTAssertEqual(s.echoContext("block:1a").foreground, "zsh")
        XCTAssertNotEqual(place(), .field(.claude))
    }

    private static let claude: JSONObject = ["foreground": ["name": "claude", "pid": 7] as JSONObject]

    private func blockEvent(_ rig: Rig, _ block: String, _ name: String, _ payload: JSONObject) {
        rig.server.handleBlockEvent(sessionID: "session:1", ["block_id": block, "name": name, "payload": payload])
    }

    /// Sends a message to `block` as Compose does, up to its delivery. What is listed goes to `sent`.
    private func deliver(_ text: String, _ rig: Rig, _ block: String, sent: @escaping @MainActor (String) -> Void) {
        let s = rig.server
        let note = SentNote(text, PaneMessages(list: RecentMessages(), agent: { s.agentInFront(block) },
                                               isStill: { await s.isStillInFront($0, block) }, sent: sent, add: { _ in }), bracketedPaste: true)
        note.leaves(bracketedPaste: true)
        note.leaves(bracketedPaste: true)
        note.ended(.delivered)
    }

    /// An ordinary message to an ordinary agent is listed, for one call: in a pane that was there,
    /// and in new ones, whose events come before their view, or during their first read.
    func testAMessageToAnAgentIsListedInANewPaneToo() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        rig.fake.reply("\(Self.terminal).process", Self.claude)
        await rig.connect()
        for (block, during) in [("block:1a", false), ("block:1c", false), ("block:1d", true)] {
            if block != "block:1a" {
                if during { rig.fake.delay("\(Self.terminal).program_status", seconds: 0.5) }
                rig.setViewExtra(block)
                rig.fake.send(session: "session:1", event: "block_created", ["block_id": block])
                rig.fake.send(session: "session:1", event: "block_event", ["block_id": block, "name": "title_changed", "payload": ["title": "zsh"] as JSONObject])
                rig.fake.send(session: "session:1", event: "block_event", ["block_id": block, "name": "process_changed", "payload": Self.claude])
                if during {
                    let out = await eventually { self.statusReads(rig, block) == 1 }
                    XCTAssertTrue(out)
                    blockEvent(rig, block, "program_status_changed", ["id": "claude", "record": ["id": "claude", "app": "claude", "state": "idle"] as JSONObject])
                }
            }
            let known = await eventually { s.agentInFront(block) != nil }
            XCTAssertTrue(known, "\(block) \(snapshot(s))")
            rig.fake.forget()
            var sent: [String] = []
            deliver("fix it", rig, block) { sent.append($0) }
            let listed = await eventually { !sent.isEmpty }
            XCTAssertTrue(listed, block)
            XCTAssertEqual(sent, ["fix it"])
            XCTAssertEqual(rig.fake.calls("\(Self.terminal).process").map { $0.str("block_id") }, [block])
            XCTAssertEqual(statusReads(rig), 0, "one call")
        }
    }

    /// The pane may take a message in a shell or at a password prompt before the events say so.
    /// The read after the delivery decides, and anything in between that casts doubt.
    func testAMessageIsNotListedWhenItsAgentMayHaveGone() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server, block = "block:1a"
        let process = "\(Self.terminal).process"
        func status(_ state: String, _ kind: String? = nil) {
            var record: JSONObject = ["id": "claude", "app": "claude", "state": state]
            record["kind"] = kind
            blockEvent(rig, block, "program_status_changed", ["id": "claude", "record": record])
        }
        rig.fake.reply(process, Self.claude)
        await rig.connect()
        let zsh: JSONObject = ["foreground": ["name": "zsh", "pid": 3] as JSONObject]
        var exited = Self.claude
        exited["last_exit"] = ["code": 0] as JSONObject
        let cases: [(String, FakeRexServer.Reply, Bool, @MainActor () -> Void)] = [
            ("nothing", .result(Self.claude), true, {}),
            ("it works on it", .result(Self.claude), true, { status("working") }),
            ("a shell", .result(zsh), false, {}),
            ("another claude", .result(["foreground": ["name": "claude", "pid": 8] as JSONObject]), false, {}),
            ("it ended", .result(exited), false, {}),
            ("no answer", .error(code: "internal", status: 500), false, {}),
            ("another program for a moment", .result(Self.claude), false, {
                self.blockEvent(rig, block, "process_changed", zsh)
                self.blockEvent(rig, block, "process_changed", Self.claude)
            }),
            ("a sign-in for a moment", .result(Self.claude), false, { status("blocked", "auth"); status("working") }),
            ("its record went", .result(Self.claude), false, { self.blockEvent(rig, block, "program_status_removed", ["ids": ["claude"]]) }),
            ("a dropped event", .result(Self.claude), false, { self.drop(rig, "block_event", session: "session:1", block: block, name: "bell") }),
            ("a gap", .result(Self.claude), false, { s.scheduleResync(after: 0) }),
            ("a new connection", .result(Self.claude), false, { rig.fake.dropAll() }),
        ]
        for (what, answer, listed, meanwhile) in cases {
            let ready = await eventually { s.agentInFront(block) != nil && !s.syncing }
            XCTAssertTrue(ready, "before \(what): \(snapshot(s))")
            rig.fake.forget()
            rig.fake.reply(process, answer)
            rig.fake.delay(process, seconds: 0.3)
            var sent: [String] = []
            deliver("secret", rig, block) { sent.append($0) }
            let asked = await eventually { rig.fake.count(process) == 1 }
            XCTAssertTrue(asked, what)
            meanwhile()
            try? await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(sent, listed ? ["secret"] : [], what)
            rig.fake.delay(process, seconds: 0)
            rig.fake.reply(process, Self.claude)
            status("idle")
        }
    }

    /// A read's answer may be older than an event that was dropped after the read was asked for:
    /// it doesn't make the agent known again.
    func testAnAnswerFromBeforeADroppedEventLeavesTheAgentUnknown() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server, title = "\(Self.terminal).title", status = "\(Self.terminal).program_status"
        rig.fake.reply("\(Self.terminal).process", Self.claude)
        await rig.connect()
        XCTAssertNotNil(s.agentInFront("block:1a"))
        rig.fake.forget()
        rig.fake.delay(status, seconds: 1)
        rig.fake.reply(title, ["title": "older"])
        drop(rig, "block_event", session: "session:1", block: "block:1a", name: "program_status_changed")
        let first = await eventually { rig.fake.count(status) == 1 && rig.fake.count(title) == 1 }
        XCTAssertTrue(first)
        rig.fake.delay(status, seconds: 3)
        rig.fake.reply(title, ["title": "newer"])
        drop(rig, "block_event", session: "session:1", block: "block:1a", name: "program_status_changed")
        let answered = await eventually { s.meta["block:1a"]?.title == "older" }
        XCTAssertTrue(answered)
        XCTAssertNil(s.agentInFront("block:1a"))
        let known = await eventually { s.agentInFront("block:1a") != nil }
        XCTAssertTrue(known)
        XCTAssertEqual(s.meta["block:1a"]?.title, "newer")
    }

    private static let process = "\(terminal).process"
    private static func idle(_ id: String) -> JSONObject { ["id": id, "app": "claude", "state": "idle"] }

    /// Starts a read of block 1a with `begin` and has its agent report idle once the statuses were
    /// asked for, while the program's answer is still held. The server has news of another record too.
    private func idleDuringARead(_ rig: Rig, _ begin: () -> Void) async {
        rig.setStatus("block:1a", [Self.working, Self.idle("other")])
        rig.fake.forget()
        rig.fake.delay(Self.process, seconds: 2)
        begin()
        let out = await eventually { self.statusReads(rig, "block:1a") == 1 && rig.fake.count(Self.process) >= 1 }
        XCTAssertTrue(out, "the read has left")
        rig.fake.send(session: "session:1", event: "block_event", [
            "block_id": "block:1a", "name": "program_status_changed",
            "payload": ["id": "claude", "record": Self.idle("claude")] as JSONObject])
        let heard = await eventually { rig.server.currentMeta("block:1a")?.statuses["claude"]?.state == "idle" }
        XCTAssertTrue(heard)
        XCTAssertNil(rig.server.agentInFront("block:1a"), "heard before the program's answer")
        rig.fake.delay(Self.process, seconds: 0)
    }

    /// The agent is known after `idleDuringARead`, from that one read, and a message to it is listed.
    private func expectListed(_ rig: Rig) async {
        let s = rig.server
        let known = await eventually { s.agentInFront("block:1a") != nil }
        XCTAssertTrue(known, snapshot(s))
        XCTAssertEqual(s.currentMeta("block:1a")?.statuses.mapValues(\.state), ["claude": "idle", "other": "idle"],
                       "the event's record, and the answer's other one")
        var sent: [String] = []
        deliver("fix it", rig, "block:1a") { sent.append($0) }
        let listed = await eventually { !sent.isEmpty }
        XCTAssertTrue(listed)
        await quiet()
        XCTAssertEqual(statusReads(rig, "block:1a"), 1, "nothing was read again")
    }

    /// A status event while a dropped event's read is out leaves the agent known.
    func testAStatusDuringADroppedEventsReadLeavesTheAgentKnown() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        rig.fake.reply(Self.process, Self.claude)
        await rig.connect()
        await idleDuringARead(rig) { drop(rig, "block_event", session: "session:1", block: "block:1a", name: "program_status_changed") }
        await expectListed(rig)
    }

    /// The same during a full read on a connection that was read before. No read failed, so a
    /// return to the front reads nothing, and a later read of the pane counts like any other.
    func testAStatusDuringAResyncLeavesTheAgentKnown() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        rig.fake.reply(Self.process, Self.claude)
        await rig.connect()
        await idleDuringARead(rig) { s.scheduleResync(after: 0) }
        await rig.settle()
        await expectListed(rig)
        rig.fake.forget()
        s.resume()
        await quiet()
        XCTAssertEqual(rig.fake.requests.map(\.method), [])

        rig.setStatus("block:1a", [Self.idle("claude")])
        drop(rig, "block_event", session: "session:1", block: "block:1a", name: "program_status_removed")
        let gone = await eventually { s.currentMeta("block:1a")?.statuses.count == 1 && s.agentInFront("block:1a") != nil }
        XCTAssertTrue(gone, snapshot(s))
    }

    /// Reports of an agent at work, one every 20 ms for `seconds`, as they come over the connection.
    private func reportWork(_ rig: Rig, _ block: String, seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        var n = 0
        repeat {
            n += 1
            statusEvent(rig, block, session: "session:1", ["id": "claude", "app": "claude", "state": "working", "msg": "step \(n)"])
            try? await Task.sleep(for: .milliseconds(20))
        } while Date() < end
    }

    /// An agent at work reports all the time, also while its pane is read: one read makes it known,
    /// for a dropped event, a full read and a new pane.
    func testAPaneWhoseStatusChangesAllTheTimeIsReadOnce() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        rig.fake.reply(Self.process, Self.claude)
        await rig.connect()
        let reads: [(String, String, @MainActor () -> Void)] = [
            ("a dropped event", "block:1a", { self.drop(rig, "block_event", session: "session:1", block: "block:1a", name: "program_status_changed") }),
            ("a full read", "block:1a", { s.scheduleResync(after: 0) }),
            ("a new pane", "block:1c", {
                rig.setViewExtra("block:1c")
                rig.fake.send(session: "session:1", event: "block_created", ["block_id": "block:1c"])
            }),
        ]
        for (what, block, begin) in reads {
            rig.setStatus(block, [Self.idle("claude")])
            rig.fake.forget()
            rig.fake.delay(Self.process, seconds: 2)
            begin()
            let out = await eventually { self.statusReads(rig, block) >= 1 && rig.fake.count(Self.process) >= 1 }
            XCTAssertTrue(out, what)
            rig.fake.delay(Self.process, seconds: 0)
            await reportWork(rig, block, seconds: 0.5)
            XCTAssertNil(s.agentInFront(block), "\(what): its answer is still held")
            // No event from here: what the answer leaves is what is looked at.
            let known = await eventually { s.agentInFront(block) != nil }
            XCTAssertTrue(known, "\(what): \(snapshot(s))")
            XCTAssertEqual(s.currentMeta(block)?.statuses.mapValues(\.state), ["claude": "working"], what)
            await reportWork(rig, block, seconds: 1)
            await quiet()
            XCTAssertEqual(statusReads(rig, block), 1, what)
        }
    }

    /// Live removals while a pane is read: the older answer brings none of them back. One that was
    /// removed and set again stays as it was set, and what no event named is the answer's.
    func testRecordsRemovedDuringAReadStayAway() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        rig.fake.reply(Self.process, Self.claude)
        let all = ["a", "b", "c", "claude"]
        rig.setStatus("block:1a", [Self.idle("a"), Self.idle("b"), Self.idle("c"), Self.working])
        await rig.connect()
        XCTAssertEqual(s.currentMeta("block:1a")?.statuses.keys.sorted(), all)
        rig.setStatus("block:1a", all.map(Self.idle))
        rig.fake.forget()
        rig.fake.delay(Self.process, seconds: 2)
        drop(rig, "block_event", session: "session:1", block: "block:1a", name: "program_status_changed")
        let out = await eventually { self.statusReads(rig, "block:1a") == 1 && rig.fake.count(Self.process) == 1 }
        XCTAssertTrue(out)
        rig.fake.send(session: "session:1", event: "block_event", [
            "block_id": "block:1a", "name": "program_status_removed", "payload": ["ids": ["a", "b"]] as JSONObject])
        statusEvent(rig, "block:1a", session: "session:1", ["id": "b", "app": "claude", "state": "done"])
        let heard = await eventually { s.currentMeta("block:1a")?.statuses.mapValues(\.state) == ["b": "done", "c": "idle", "claude": "working"] }
        XCTAssertTrue(heard, "the removals came before the answer")
        XCTAssertTrue(s.isReadingMeta("block:1a"))
        let ended = await eventually { !s.isReadingMeta("block:1a") }
        XCTAssertTrue(ended)
        XCTAssertEqual(s.currentMeta("block:1a")?.statuses.mapValues(\.state), ["b": "done", "c": "idle", "claude": "idle"])
        XCTAssertNotNil(s.agentInFront("block:1a"))
        XCTAssertEqual(statusReads(rig, "block:1a"), 1)
    }

    /// Two reads of a pane are out and the newer one answers first: the older one changes nothing,
    /// so a wait that ended meanwhile doesn't come back, and what is known stays known.
    func testAnOlderReadThatAnswersLastChangesNothing() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server, title = "\(Self.terminal).title"
        rig.fake.reply(Self.process, Self.claude)
        rig.setStatus("block:1a", [["id": "a", "app": "claude", "state": "blocked", "kind": "question"], Self.working])
        await rig.connect()
        XCTAssertEqual(s.currentMeta("block:1a")?.topStatus?.state, "blocked")
        rig.fake.forget()
        rig.fake.reply(title, ["title": "older"])
        rig.fake.delay(Self.process, seconds: 3)
        s.scheduleResync(after: 0)
        let out = await eventually { self.statusReads(rig, "block:1a") == 1 && rig.fake.count(Self.process) == 4 && rig.fake.count(title) == 4 }
        XCTAssertTrue(out)
        rig.fake.delay(Self.process, seconds: 0)
        rig.fake.reply(title, ["title": "newer"])
        rig.setStatus("block:1a", [Self.idle("claude")])
        statusEvent(rig, "block:1a", session: "session:1", Self.idle("claude"))
        drop(rig, "block_event", session: "session:1", block: "block:1a", name: "program_status_removed")
        let newer = await eventually { s.metaKnown("block:1a") && s.currentMeta("block:1a")?.title == "newer" }
        XCTAssertTrue(newer, snapshot(s))
        XCTAssertTrue(s.syncing, "the older read is still out")
        XCTAssertEqual(s.currentMeta("block:1a")?.statuses.mapValues(\.state), ["claude": "idle"])
        await rig.settle()
        XCTAssertFalse(s.syncing)
        XCTAssertEqual(s.currentMeta("block:1a")?.statuses.mapValues(\.state), ["claude": "idle"], "the wait that ended stays away")
        XCTAssertEqual(s.currentMeta("block:1a")?.title, "newer")
        XCTAssertNotNil(s.agentInFront("block:1a"), snapshot(s))
        XCTAssertEqual(statusReads(rig, "block:1a"), 2)
    }

    /// The connection drops while a read is half answered: nothing of it is taken.
    func testAReadOfALostConnectionChangesNothing() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        rig.fake.reply(Self.process, Self.claude)
        await rig.connect()
        rig.setStatus("block:1a", [Self.idle("claude")])
        rig.fake.forget()
        rig.fake.delay(Self.process, seconds: 5)
        drop(rig, "block_event", session: "session:1", block: "block:1a", name: "program_status_changed")
        let out = await eventually { self.statusReads(rig, "block:1a") == 1 && rig.fake.count(Self.process) == 1 }
        XCTAssertTrue(out)
        // Long enough for the status answer to be in.
        try? await Task.sleep(for: .milliseconds(300))
        rig.fake.delay("session.bootstrap", seconds: 2)
        rig.fake.dropAll()
        let ended = await eventually { !s.isReadingMeta("block:1a") }
        XCTAssertTrue(ended)
        XCTAssertEqual(s.currentMeta("block:1a")?.topStatus?.state, "working")
        XCTAssertNil(s.knownMeta["block:1a"])
    }

    /// A new pane whose statuses couldn't be read, on a connection that stays up, is asked for them
    /// once more, and only once.
    func testANewPanesFailedStatusReadIsAskedOnceMore() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        rig.fake.reply(Self.process, Self.claude)
        await rig.connect()
        rig.fake.delay("\(Self.terminal).program_status", seconds: 0.5)
        for (block, answers) in [("block:1c", true), ("block:1d", false)] {
            rig.failStatus([block])
            rig.setStatus(block, [Self.idle("claude"), Self.idle("other")])
            rig.fake.forget()
            rig.setViewExtra(block)
            rig.fake.send(session: "session:1", event: "block_created", ["block_id": block])
            let first = await eventually { self.statusReads(rig, block) == 1 }
            XCTAssertTrue(first, block)
            if answers { rig.failStatus([]) }
            let second = await eventually { self.statusReads(rig, block) == 2 }
            XCTAssertTrue(second, block)
            // Events while it is out don't take it away, nor ask for more.
            await reportWork(rig, block, seconds: 0.1)
            try? await Task.sleep(for: .milliseconds(1500))
            XCTAssertEqual(statusReads(rig, block), 2, block)
            XCTAssertEqual(rig.fake.calls(Self.process).filter { $0.str("block_id") == block }.count, 1, block)
            XCTAssertEqual(s.agentInFront(block) != nil, answers, "\(block) \(snapshot(s))")
            if answers {
                XCTAssertEqual(s.currentMeta(block)?.statuses.mapValues(\.state), ["claude": "working", "other": "idle"])
            }
        }
    }

    /// An agent that reports all the time while the phone connects again: the first read shows its
    /// pane in the pickers, once, and never with the wait from before.
    func testAPaneThatReportsAllTheTimeShowsAfterAReconnect() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        rig.fake.reply(Self.process, Self.claude)
        rig.setStatus("block:1a", [Self.working, ["id": "other", "app": "claude", "state": "blocked", "kind": "question"]])
        rig.setStatus("block:1b", [])
        await rig.connect()
        XCTAssertEqual(SessionState.shown(s)?["session:1"]?.top, "blocked")

        rig.setStatus("block:1a", [Self.idle("claude"), Self.idle("other")])
        rig.fake.forget()
        rig.fake.delay("\(Self.terminal).program_status", seconds: 0.5)
        rig.fake.dropAll()
        let out = await eventually { s.connectionSerial == 2 && self.statusReads(rig, "block:1a") >= 1 }
        XCTAssertTrue(out, snapshot(s))
        var shown: [String?] = []
        let end = Date().addingTimeInterval(2.5)
        while Date() < end {
            await reportWork(rig, "block:1a", seconds: 0)
            if let states = SessionState.shown(s) { shown.append(states["session:1"]?.top) }
        }
        await rig.settle()
        XCTAssertFalse(shown.isEmpty, "the first read ended under the reports")
        XCTAssertEqual(Set(shown), ["working"], "from the first moment on")
        XCTAssertTrue(s.unreadStates.isEmpty)
        await quiet()
        XCTAssertEqual(s.currentMeta("block:1a")?.statuses.mapValues(\.state), ["claude": "working", "other": "idle"])
        XCTAssertEqual(statusReads(rig, "block:1a"), 1)
    }

    /// From the moment the server says that a session's layout changed until it is read again,
    /// where its panes are isn't known (`NextAgent`). A change while it is read asks once more.
    func testAChangedLayoutIsUnknownUntilItIsRead() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        await rig.connect()
        let settled = await eventually { s.layoutKnown("session:1") && s.layoutKnown("session:2") }
        XCTAssertTrue(settled, snapshot(s))
        rig.fake.delay("session.view", seconds: 0.5)
        let before = rig.fake.count("session.view")
        rig.fake.send(session: "session:1", event: "session_view_changed", ["revision": 90])
        let unknown = await eventually { !s.layoutKnown("session:1") }
        XCTAssertTrue(unknown)
        XCTAssertTrue(s.layoutKnown("session:2"))
        let out = await eventually { rig.fake.count("session.view") == before + 1 }
        XCTAssertTrue(out)
        s.handle(event: ["type": "session_event", "payload": ["session_id": "session:1", "event":
            ["type": "session_view_changed", "payload": ["revision": 91]] as JSONObject] as JSONObject])
        let known = await eventually { s.layoutKnown("session:1") }
        XCTAssertTrue(known)
        XCTAssertEqual(rig.fake.count("session.view"), before + 2, "the first answer was older than the change")
    }

    /// The answer to a close question waits for the layout that is being read. Close Other Tabs
    /// ends at a tab with a pane the question didn't hold, and on another connection.
    func testACloseAnswerHoldsForWhatWasAsked() async throws {
        let rig = try await Rig(revision: 33)
        defer { rig.stop() }
        let s = rig.server
        await rig.connect()
        rig.fake.reply("session.close_window", [:])
        let session = s.closeQuestion("session:1", .session, says: .session(name: "label session:1"))
        let before = await s.mayClose(session)
        XCTAssertTrue(before)
        rig.fake.delay("session.view", seconds: 0.3)
        rig.setViewExtra("block:new")
        s.refreshView("session:1")
        let after = await s.mayClose(session)
        XCTAssertFalse(after, "a pane came")
        rig.fake.delay("session.view", seconds: 0)

        await rig.setTabs(["7", "8", "9"])
        let tabs = ["window:7", "window:8", "window:9"]
        var others = s.closeQuestion("session:1", .tabs(tabs, keeping: "window:1"), says: .several(3, agent: true))
        others.serial -= 1
        await s.closeWindows("session:1", tabs, asked: others)
        XCTAssertEqual(rig.fake.count("session.close_window"), 0)
        others.serial += 1
        others.facts.panes.remove("block:8")
        await s.closeWindows("session:1", tabs, asked: others)
        XCTAssertEqual(rig.fake.calls("session.close_window").map { $0.str("window_id") }, ["window:7"])
    }

    private func statusEvent(_ rig: Rig, _ block: String, session: String, _ record: JSONObject) {
        rig.fake.send(session: session, event: "block_event", [
            "block_id": block, "name": "program_status_changed",
            "payload": ["id": record["id"] ?? "", "record": record] as JSONObject,
        ])
    }

    /// Every report of a wait is told, so the snapshot can name the newest: also the same words
    /// again before a flush, which change nothing on screen.
    func testEveryReportOfAWaitIsToldForTheSnapshot() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        var told = 0
        rig.server.waitReported = { told += 1 }
        for (at, state) in [("1", "blocked"), ("2", "working"), ("3", "blocked"), ("4", "blocked")] {
            rig.server.handleBlockEvent(sessionID: "session:2", [
                "block_id": "block:2a", "name": "program_status_changed",
                "payload": ["id": "claude", "record": ["id": "claude", "app": "claude", "state": state, "msg": "Run it?",
                                                       "updated_at": at] as JSONObject] as JSONObject])
        }
        XCTAssertEqual(told, 3)
        XCTAssertEqual(GlanceSource.current(rig.server.currentMeta("block:2a"))?.at, "4")
        // One that no event brought, found by a read; a read that finds the same says nothing.
        rig.setStatus("block:2a", [["id": "claude", "app": "claude", "state": "blocked", "msg": "Run it?", "updated_at": "5"]])
        for loads in 2...3 {
            rig.server.scheduleResync(after: 0)
            await rig.settle(keymapLoads: loads)
            XCTAssertEqual(told, 4)
        }
        XCTAssertEqual(GlanceSource.current(rig.server.currentMeta("block:2a"))?.at, "5")
        // Another program in the pane waits as well. When the first is gone the pane still waits,
        // with nothing else changed on screen, for the other's report.
        rig.server.handleBlockEvent(sessionID: "session:2", [
            "block_id": "block:2a", "name": "program_status_changed",
            "payload": ["id": "zz", "record": ["id": "zz", "app": "claude", "state": "blocked", "msg": "Run it?",
                                               "updated_at": "6"] as JSONObject] as JSONObject])
        let two = GlanceSource.current(rig.server.currentMeta("block:2a"))?.record
        told = 0
        rig.server.handleBlockEvent(sessionID: "session:2", ["block_id": "block:2a", "name": "program_status_removed",
                                                             "payload": ["ids": [two ?? ""]] as JSONObject])
        XCTAssertNotEqual(GlanceSource.current(rig.server.currentMeta("block:2a"))?.record, two)
        XCTAssertEqual(told, 1)
    }

    /// The same result said again changes nothing the lists read, whatever its time. One that comes
    /// after more work, or after reports may have been missed, is another result.
    func testAResultSaidAgainIsTheSameOneOnlyWhileNothingWasMissed() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        // Only the record under test: a working one would be the pane's top.
        rig.setStatus("block:2a", [])
        await rig.connect()
        let s = rig.server
        var told: [[String]] = []
        s.resultRepeated = { told.append([$0, $1.at, $2.at]) }
        func report(_ state: String, _ at: String, _ words: String = "All tests pass") {
            s.handleBlockEvent(sessionID: "session:2", [
                "block_id": "block:2a", "name": "program_status_changed",
                "payload": ["id": "", "record": ["id": "", "app": "claude", "state": state, "msg": words,
                                                 "updated_at": at] as JSONObject] as JSONObject])
        }
        func shown() -> String? {
            s.applyPendingMeta()
            return s.currentAgentKeys().first { $0.blockID == "block:2a" }?.result?.at
        }
        report("done", "1")
        XCTAssertEqual(shown(), "1")
        let keys = s.currentAgentKeys(), meta = s.meta["block:2a"]
        report("done", "2")
        report("done", "3")
        XCTAssertEqual(shown(), "1")
        XCTAssertEqual(s.currentAgentKeys(), keys)
        XCTAssertEqual(s.meta["block:2a"], meta, "nothing draws again")
        XCTAssertEqual(told, [["block:2a", "1", "2"], ["block:2a", "1", "3"]])

        // It worked in between, too briefly for any row to show it.
        report("working", "4")
        report("done", "5")
        XCTAssertEqual(shown(), "5")
        // Other words are another result.
        report("done", "6", "Pushed")
        XCTAssertEqual(shown(), "6")
        // Between these two anything may have been missed.
        s.agentsWentStale()
        report("done", "7", "Pushed")
        XCTAssertEqual(shown(), "7")
        XCTAssertEqual(told.count, 2)
        // Working and waiting agents show no result.
        report("working", "8")
        XCTAssertNil(shown())
        report("blocked", "9")
        XCTAssertNil(shown())
    }

    /// A pane with two reporters whose read failed after a reconnect: an event changes one of
    /// them, so the other's old wait would come back with it. The pane stays out of the pickers
    /// until a read of its records answers, which the event asks for; then both show as they are.
    func testAnEventForOneReporterLeavesAnUnreadPaneHiddenUntilItsReadAnswers() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        func shown() -> [String: SessionState]? { SessionState.shown(s) }
        func a(_ state: String, why: String? = nil) -> JSONObject {
            var r: JSONObject = ["id": "a", "app": "claude", "state": state]
            if let why { r["kind"] = why }
            return r
        }
        func b(_ state: String) -> JSONObject { ["id": "b", "app": "my-tool", "state": state] }
        func statusReads() -> Int { rig.fake.count("\(Self.terminal).program_status") }
        rig.setStatus("block:2b", [])
        rig.setStatus("block:2a", [a("blocked", why: "permission"), b("working")])
        await rig.connect()
        XCTAssertEqual(shown()?["session:2"], SessionState(top: "blocked", waiting: 1, why: "permission"))

        // Away, A's question was answered. The reconnect's read of the pane fails.
        rig.setStatus("block:2a", [a("idle"), b("working")])
        rig.failStatus(["block:2a"])
        rig.fake.dropAll()
        _ = await eventually { s.connectionSerial == 2 }
        await rig.settle(keymapLoads: 2)
        _ = await eventually { s.statesLoaded }
        XCTAssertEqual(s.unreadStates, ["block:2a"], snapshot(s))
        XCTAssertNil(shown()?["session:2"])

        // B reports done; the read it asks for fails: A's old wait never shows.
        var before = statusReads()
        statusEvent(rig, "block:2a", session: "session:2", b("done"))
        let asked = await eventually { statusReads() > before && s.meta["block:2a"]?.statuses["b"]?.state == "done" }
        XCTAssertTrue(asked, snapshot(s))
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(s.unreadStates, ["block:2a"])
        XCTAssertEqual(s.meta["block:2a"]?.statuses["a"]?.state, "blocked", "the old record is still in meta")
        XCTAssertNil(shown()?["session:2"])

        // Its next event's read answers: both records as they are.
        rig.failStatus([])
        rig.setStatus("block:2a", [a("idle"), b("done")])
        before = statusReads()
        statusEvent(rig, "block:2a", session: "session:2", b("done"))
        let read = await eventually { s.unreadStates.isEmpty }
        XCTAssertTrue(read, snapshot(s))
        XCTAssertEqual(statusReads(), before + 1, "one read for the event")
        XCTAssertEqual(s.meta["block:2a"]?.statuses["a"]?.state, "idle")
        XCTAssertEqual(s.meta["block:2a"]?.statuses["b"]?.state, "done")
        XCTAssertEqual(shown()?["session:2"], SessionState(top: "done"))
    }

    /// A status event flushed while the first read after a reconnect is still out, with reads
    /// that answer: the pane ends up read and shown.
    func testAStatusEventDuringTheFirstReadLeavesNoPaneUnread() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        await rig.connect()
        rig.fake.delay("\(Self.terminal).program_status", seconds: 0.6)
        let before = rig.fake.count("\(Self.terminal).program_status")
        rig.fake.dropAll()
        _ = await eventually { s.connectionSerial == 2 }
        let out = await eventually { rig.fake.count("\(Self.terminal).program_status") > before }
        XCTAssertTrue(out, snapshot(s))
        statusEvent(rig, "block:1a", session: "session:1", ["id": "claude", "app": "claude", "state": "done"])
        let flushed = await eventually { s.meta["block:1a"]?.topStatus?.state == "done" }
        XCTAssertTrue(flushed, "the event is applied before the reads answer")
        await rig.settle(keymapLoads: 2)
        let settled = await eventually { s.statesLoaded && s.unreadStates.isEmpty }
        XCTAssertTrue(settled, "\(s.unreadStates) \(snapshot(s))")
        XCTAssertEqual(SessionState.shown(s)?["session:1"]?.top, "working", "the server's records, read")
    }

    private func statusReads(_ rig: Rig, _ block: String? = nil) -> Int {
        let calls = rig.fake.calls("\(Self.terminal).program_status")
        guard let block else { return calls.count }
        return calls.filter { $0.str("block_id") == block }.count
    }

    /// Drops the connection with these panes' status reads failing, and waits for the new one's
    /// first read: they are unread then.
    private func reconnectUnread(_ rig: Rig, _ blocks: Set<String>, serial: Int) async {
        rig.failStatus(blocks)
        rig.fake.dropAll()
        _ = await eventually { rig.server.connectionSerial == serial }
        await rig.settle(keymapLoads: serial)
        _ = await eventually { rig.server.statesLoaded }
    }

    private static let working: JSONObject = ["id": "claude", "app": "claude", "state": "working"]

    /// Events while a pane's own read is out, then the read fails: nothing more is read.
    func testAReadThatFailsAfterEventsAsksForNoMore() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        await rig.connect()
        await reconnectUnread(rig, ["block:2a"], serial: 2)
        XCTAssertEqual(s.unreadStates, ["block:2a"], snapshot(s))
        rig.fake.delay("\(Self.terminal).program_status", seconds: 0.5)
        let before = statusReads(rig, "block:2a")
        statusEvent(rig, "block:2a", session: "session:2", Self.working)
        let out = await eventually { self.statusReads(rig, "block:2a") == before + 1 }
        XCTAssertTrue(out)
        statusEvent(rig, "block:2a", session: "session:2", Self.working)
        statusEvent(rig, "block:2a", session: "session:2", Self.working)
        try? await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(statusReads(rig, "block:2a"), before + 1, "a failure ends it, events or not")
        XCTAssertEqual(s.unreadStates, ["block:2a"])
    }

    /// A pane's read is out when the connection drops: whatever it answers counts for nothing on
    /// the new connection and starts nothing there.
    func testAReadFromAnEarlierConnectionChangesNothing() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        await rig.connect()
        await reconnectUnread(rig, ["block:2a"], serial: 2)
        rig.fake.delay("\(Self.terminal).program_status", seconds: 1)
        let before = statusReads(rig, "block:2a")
        statusEvent(rig, "block:2a", session: "session:2", Self.working)
        let out = await eventually { self.statusReads(rig, "block:2a") == before + 1 }
        XCTAssertTrue(out)
        // An event marks it superseded, which would ask for another read if it counted.
        statusEvent(rig, "block:2a", session: "session:2", Self.working)
        await reconnectUnread(rig, ["block:2a"], serial: 3)
        XCTAssertEqual(s.unreadStates, ["block:2a"], snapshot(s))
        let afterSync = statusReads(rig, "block:2a")
        try? await Task.sleep(for: .milliseconds(2500))
        XCTAssertEqual(statusReads(rig, "block:2a"), afterSync, "nothing started on the new connection")
        XCTAssertEqual(s.unreadStates, ["block:2a"])
    }

    /// Fifty unread panes, three events each: one read per pane, and no table of reads for
    /// every event to walk.
    func testManyUnreadPanesWithEventsReadEachOnce() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let s = rig.server
        let extra = (0..<48).map { "block:1x\($0)" }
        for b in extra { rig.setViewExtra(b) }
        await rig.connect()
        let panes = ["block:1a", "block:1b"] + extra
        await reconnectUnread(rig, Set(panes), serial: 2)
        XCTAssertEqual(s.unreadStates.count, 50, snapshot(s))
        rig.fake.delay("\(Self.terminal).program_status", seconds: 0.5)
        let before = statusReads(rig)
        for _ in 0..<3 {
            for p in panes { statusEvent(rig, p, session: "session:1", Self.working) }
        }
        let out = await eventually { self.statusReads(rig) >= before + 50 }
        XCTAssertTrue(out, "\(self.statusReads(rig) - before) reads")
        XCTAssertTrue(s.metaReads.isEmpty, "a pane's own read keeps no entry that every event updates")
        try? await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(statusReads(rig), before + 50, "one read per pane however many events")
    }

    func testCapabilitiesFollowTheServer() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        let caps = rig.server.capabilities
        XCTAssertEqual(caps.revision, 18)
        XCTAssertTrue(caps.supports(15))
        XCTAssertEqual(caps.hostID, "host-a")
        XCTAssertEqual(caps.method("list_dir", creator: Self.terminal, host: "host-a"), .present)
        XCTAssertEqual(caps.event("progress_report", creator: Self.terminal, host: "host-a"), .present)
        XCTAssertEqual(caps.method("list_dir", creator: Self.terminal, host: "host-b"), .absent)
        XCTAssertEqual(rig.fake.count("block_creator.list"), 1, "once per sync")
        caps.record(method: "list_dir", host: "host-a", .present, serial: rig.server.connectionSerial)
        XCTAssertEqual(caps.probe(method: "list_dir", host: "host-a"), true)

        // The server is downgraded under the app: a new welcome at 13, and an older creator list.
        rig.fake.play(revision: 13, serverRevision: 13)
        rig.fake.reply("block_creator.list", ["creators": [["name": Self.terminal, "host_id": "host-a",
                                                           "api": ["methods": ["write": [:]], "events": ["bell": [:]]]] as JSONObject]])
        rig.fake.dropAll()
        _ = await eventually { rig.server.connectionSerial == 2 }
        await rig.settle(keymapLoads: 2)
        XCTAssertEqual(caps.revision, 13)
        XCTAssertFalse(caps.supports(15), "what needs revision 15 hides")
        XCTAssertNil(caps.probe(method: "list_dir", host: "host-a"), "a probe's answer belongs to its connection")
        XCTAssertEqual(caps.method("list_dir", creator: Self.terminal, host: "host-a"), .absent)
        XCTAssertEqual(caps.event("progress_report", creator: Self.terminal, host: "host-a"), .absent)
        do {
            try await rig.server.control.blockCall("\(Self.terminal).ports", session: "session:1", block: "block:1a")
            XCTFail("ports needs revision 15")
        } catch {
            XCTAssertEqual((error as? RexError)?.code, "revision_too_low")
        }
        XCTAssertEqual(rig.fake.count("\(Self.terminal).ports"), 0)

        // And updated again: it shows again, with no restart of the app.
        rig.fake.play(revision: 18, serverRevision: 18)
        rig.fake.reply("block_creator.list", Self.creators())
        rig.fake.dropAll()
        _ = await eventually { rig.server.connectionSerial == 3 }
        await rig.settle(keymapLoads: 3)
        XCTAssertTrue(caps.supports(15))
        XCTAssertEqual(caps.method("list_dir", creator: Self.terminal, host: "host-a"), .present)
    }

    /// The list is about 70 KB: one read per server process and revision, whatever else syncs.
    func testAResyncAndAReconnectToTheSameServerDoNotReadTheCreatorsAgain() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        XCTAssertEqual(rig.fake.count("block_creator.list"), 1)

        // A resync: back in the foreground, pull to refresh, a gap in the events.
        await rig.server.bootstrap()
        rig.server.scheduleResync(after: 0)
        await rig.settle(keymapLoads: 3)
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 3)
        XCTAssertEqual(rig.fake.count("block_creator.list"), 1, "a resync reads no creators")

        // The connection drops and comes back to the same server process at the same revision.
        rig.fake.dropAll()
        _ = await eventually { rig.server.connectionSerial == 2 }
        await rig.settle(keymapLoads: 4)
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 4)
        XCTAssertEqual(rig.fake.count("block_creator.list"), 1, "nor does a reconnect to the same server")
        XCTAssertEqual(rig.server.capabilities.method("list_dir", creator: Self.terminal, host: "host-a"), .present)

        // The server restarted (another instance_id): it may be another version.
        rig.setInstance("instance-2")
        rig.fake.dropAll()
        _ = await eventually { rig.server.connectionSerial == 3 }
        await rig.settle(keymapLoads: 5)
        XCTAssertEqual(rig.fake.count("block_creator.list"), 2, "another server process is read once")
        await rig.server.bootstrap()
        XCTAssertEqual(rig.fake.count("block_creator.list"), 2)
    }

    /// A read that fails must not take away what is known: entry points would blink.
    func testAFailedCreatorReadKeepsTheKnownList() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        XCTAssertEqual(rig.server.capabilities.method("list_dir", creator: Self.terminal, host: "host-a"), .present)

        // The server answers the re-read with an error.
        rig.fake.reply("block_creator.list", .error(code: "internal", status: 500))
        rig.fake.send(session: "session:1", event: "creator_changed")
        _ = await eventually { rig.fake.count("block_creator.list") == 2 && rig.server.creatorsTask == nil }
        XCTAssertEqual(rig.server.capabilities.method("list_dir", creator: Self.terminal, host: "host-a"), .present)

        // The connection dies under a re-read (as a wake with a dead socket does).
        rig.fake.reply("block_creator.list", .none)
        rig.fake.send(session: "session:1", event: "creator_changed")
        _ = await eventually { rig.fake.count("block_creator.list") == 3 }
        rig.fake.reply("block_creator.list", Self.creators())
        rig.fake.dropAll()
        _ = await eventually { rig.server.control.state != .connected }
        XCTAssertEqual(rig.server.capabilities.method("list_dir", creator: Self.terminal, host: "host-a"), .present,
                       "a read the connection dropped under changes nothing")
        // The lost read is made up for by the next sync.
        _ = await eventually { rig.server.connectionSerial == 2 && rig.fake.count("block_creator.list") == 4 }
        XCTAssertEqual(rig.fake.count("block_creator.list"), 4)
        XCTAssertEqual(rig.server.capabilities.method("list_dir", creator: Self.terminal, host: "host-a"), .present)
    }

    /// From revision 43 one change comes as two events. The second also reaches a client with no
    /// session, alone.
    func testOneChangeOfTheCreatorsIsReadOnce() async throws {
        let rig = try await Rig(revision: 69)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        rig.fake.send(session: "session:1", event: "creator_changed")
        rig.fake.send(event: "plugins_changed", ["generation": 2])
        rig.fake.send(event: "block_creators_changed", ["generation": 2])
        let read = await eventually { rig.fake.count("block_creator.list") == 1 }
        XCTAssertTrue(read)
        await quiet()
        XCTAssertEqual(rig.fake.count("block_creator.list"), 1)

        rig.fake.send(event: "block_creators_changed", ["generation": 3])
        let again = await eventually { rig.fake.count("block_creator.list") == 2 }
        XCTAssertTrue(again)
        await quiet()
        XCTAssertEqual(Set(rig.fake.requests.map(\.method)), ["block_creator.list"], "nothing else is read")
    }

    func testCreatorsAreReadAgainWhenTheServerSaysTheyChanged() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()

        rig.fake.reply("block_creator.list", ["creators": [JSONObject]()])
        rig.fake.send(session: "session:1", event: "creator_changed")
        let again = await eventually { rig.fake.count("block_creator.list") == 1 && rig.server.capabilities.catalog?.creators.isEmpty == true }
        XCTAssertTrue(again, "creator_changed reads the list again")

        rig.fake.reply("block_creator.list", Self.creators())
        rig.fake.send(event: "hosts_changed", ["hash": "x"])
        let hosts = await eventually {
            rig.fake.count("block_creator.list") == 2 && rig.fake.count("hosts.list") == 1
                && rig.server.capabilities.catalog?.creators.count == 1
        }
        XCTAssertTrue(hosts, "a changed host list brings other creators")
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 0)
    }

    // MARK: Dropped events

    private func drop(_ rig: Rig, _ type: String, session: String? = nil, block: String? = nil, name: String? = nil) {
        var p: JSONObject = ["event_type": type, "size": 2_000_000]
        if let session { p["session_id"] = session }
        if let block { p["block_id"] = block; p["creator_name"] = Self.terminal }
        if let name { p["block_event_name"] = name }
        rig.fake.send(event: "event_dropped", p)
    }

    /// Long enough for a resync (0.25 s) or a view read (0.08 s) that shouldn't happen to happen.
    private func quiet() async { try? await Task.sleep(for: .milliseconds(600)) }

    /// Whoever waits to know the program in front hears it when the read ends, also when nothing changed.
    func testTheEndOfADroppedEventsReadIsToldWhenNothingChanged() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        var told: [Bool] = []
        rig.server.agentsKnown = { [server = rig.server] in
            told.append(server.isReadingMeta("block:1a") || server.knownMeta["block:1a"]?.contains(.foreground) != true)
        }
        drop(rig, "block_event", session: "session:1", block: "block:1a", name: "program_status_changed")
        let reading = await eventually { rig.server.isReadingMeta("block:1a") }
        XCTAssertTrue(reading)
        let ended = await eventually { told.last == false }
        XCTAssertTrue(ended, "told once it is read")
    }

    func testADroppedBlockEventReadsThatBlocksMetadataAndDoesNotBootstrap() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        XCTAssertEqual(rig.server.meta["block:1a"]?.topStatus?.state, "working")
        rig.fake.forget()
        var handled: [String] = []
        rig.server.router.on(blockEvent: "program_status_changed") { sid, bid in handled.append("\(sid ?? "-") \(bid)") }
        rig.server.router.on(blockEvent: "progress_report") { _, _ in handled.append("wrong handler") }

        // The status the dropped event carried: the agent now waits.
        rig.fake.reply("\(Self.terminal).program_status", ["records": [["id": "claude", "app": "claude", "state": "blocked", "kind": "question"] as JSONObject]])
        drop(rig, "block_event", session: "session:1", block: "block:1a", name: "program_status_changed")
        let read = await eventually { rig.server.meta["block:1a"]?.topStatus?.state == "blocked" }
        XCTAssertTrue(read, "the status is read back")
        await quiet()
        XCTAssertEqual(handled, ["session:1 block:1a"], "the handler registered for that event name runs, once")
        for m in ["program_status", "title", "process"] {
            let calls = rig.fake.calls("\(Self.terminal).\(m)")
            XCTAssertEqual(calls.count, 1, m)
            XCTAssertEqual(calls.first?.str("block_id"), "block:1a")
        }
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 0, "never a full sync")
        XCTAssertEqual(rig.fake.count("session.view"), 0)
        XCTAssertEqual(rig.fake.count("session.attach"), 0)
        XCTAssertEqual(rig.server.meta["block:1b"]?.topStatus?.state, "working", "other panes are left alone")
    }

    func testADroppedBlockEventWithoutASessionFindsItInTheViews() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        drop(rig, "block_event", block: "block:2b", name: "title_changed")
        let read = await eventually { rig.fake.count("\(Self.terminal).title") == 1 }
        XCTAssertTrue(read)
        XCTAssertEqual(rig.fake.calls("\(Self.terminal).title").first?.str("session_id"), "session:2")
        await quiet()
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 0)
    }

    func testADroppedSessionEventReadsThatSessionsViewOnce() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        for type in ["session_view_changed", "window_created", "block_closed"] { drop(rig, type, session: "session:2") }
        // Wrapped in a session_event, the wrapper names the session.
        rig.fake.send(session: "session:2", event: "event_dropped", ["event_type": "window_closed", "size": 1])
        let read = await eventually { rig.fake.count("session.view") == 1 }
        XCTAssertTrue(read)
        await quiet()
        XCTAssertEqual(rig.fake.calls("session.view").map { $0.str("session_id") }, ["session:2"], "a burst is one read")
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 0)
        XCTAssertEqual(rig.fake.count("\(Self.terminal).program_status"), 0)
    }

    func testDroppedSessionListEventsReadTheListOnce() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        // Session 1 was destroyed, 3 was created and now comes first.
        rig.setSessions(["session:3", "session:2"])
        drop(rig, "session_destroyed", session: "session:1")
        drop(rig, "session_created")
        drop(rig, "session_moved")
        let read = await eventually { rig.server.sessions.map(\.id) == ["session:3", "session:2"] && rig.server.views["session:3"] != nil }
        XCTAssertTrue(read, "\(rig.server.sessions)")
        await quiet()
        XCTAssertNil(rig.server.views["session:1"])
        XCTAssertEqual(rig.fake.count("session.list"), 1, "a burst is one read")
        XCTAssertEqual(rig.fake.calls("session.attach").map { $0.str("session_id") }, ["session:3"], "only the new session is attached")
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 0)
    }

    func testDroppedServerWideEventsReadTheirOwnState() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()

        drop(rig, "hosts_changed")
        let hosts = await eventually { rig.fake.count("hosts.list") == 1 && rig.fake.count("block_creator.list") == 1 }
        XCTAssertTrue(hosts)

        drop(rig, "keymap_changed")
        let keymap = await eventually { rig.fake.count("client.keymap") == 1 }
        XCTAssertTrue(keymap)

        drop(rig, "creator_changed", session: "session:1")
        let creators = await eventually { rig.fake.count("block_creator.list") == 2 }
        XCTAssertTrue(creators)

        await quiet()
        XCTAssertEqual(Set(rig.fake.requests.map(\.method)), ["hosts.list", "block_creator.list", "client.keymap"])
    }

    func testDroppedEventsAddressedToThisClientAreIgnored() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        for type in ["client_prompt_requested", "client_call_requested", "client_perform_requested", "client_prompt_ended",
                     "client_performed", "tailscale_status_changed"] {
            drop(rig, type)
        }
        drop(rig, "client_script_events_dropped", session: "session:1")
        await quiet()
        XCTAssertEqual(rig.fake.requests.map(\.method), [], "nothing to read, and nothing to answer")
        XCTAssertEqual(rig.server.phase, .online)
    }

    /// A dropped `client_joined`, `client_left` or `client_changed` may have been the push
    /// helper coming, going or changing: the registrar looks for it again.
    func testDroppedClientEventsMakeThePushRegistrarLookForItsHelperAgain() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let world = PushWorld()
        world.helpers.add(rig.server.id, name: "Desk")
        world.defaults.set(PushWorld.token, forKey: "pushToken.last")
        world.prefs.pushEnabled = true
        let phone = NotificationChoiceTests.Phone()
        let push = PushRegistrar(prefs: world.prefs, deviceID: "abcd1234", environment: "sandbox", defaults: world.defaults,
                                 parts: world.parts, system: phone.system)
        rig.server.push = push
        await rig.connect()
        await push.refresh()
        await eventually { world.helpers[rig.server.id].secret != nil }
        await world.quiet()

        // Nothing the registrar follows: it asks the helper nothing.
        var asked = world.helpers[rig.server.id].calls.count
        drop(rig, "client_performed")
        drop(rig, "client_prompt_requested")
        await quiet()
        XCTAssertEqual(world.helpers[rig.server.id].calls.count, asked)

        for type in ["client_changed", "client_joined", "client_left"] {
            asked = world.helpers[rig.server.id].calls.count
            drop(rig, type)
            await eventually { world.helpers[rig.server.id].calls.count > asked }
            XCTAssertGreaterThan(world.helpers[rig.server.id].calls.count, asked, "\(type): the helper is looked at again")
            await world.quiet()
        }
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 1, "and never a full sync")
    }

    func testABurstOfDroppedBlockEventsIsOneReadPerBlock() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        for name in ["program_status_changed", "title_changed", "program_status_changed", "process_changed", "progress_report"] {
            drop(rig, "block_event", session: "session:1", block: "block:1a", name: name)
        }
        drop(rig, "block_event", session: "session:2", block: "block:2b", name: "program_status_changed")
        drop(rig, "block_event", block: "block:2b", name: "title_changed")
        let read = await eventually { rig.fake.count("\(Self.terminal).program_status") == 2 }
        XCTAssertTrue(read)
        await quiet()
        for m in ["program_status", "title", "process"] {
            XCTAssertEqual(rig.fake.calls("\(Self.terminal).\(m)").compactMap { $0.str("block_id") }.sorted(), ["block:1a", "block:2b"],
                           "\(m): seven drops, one read for each of the two blocks")
        }
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 0)
    }

    /// The read for a dropped event is out when a newer status arrives live. The read's answer
    /// is the older one and must not replace it; what no live event touched is still taken.
    func testALiveStatusThatArrivesDuringTheReadWins() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        XCTAssertEqual(rig.server.meta["block:1a"]?.topStatus?.state, "working")
        rig.fake.forget()

        rig.fake.delay("\(Self.terminal).program_status", seconds: 0.5)
        rig.fake.delay("\(Self.terminal).title", seconds: 0.5)
        rig.fake.reply("\(Self.terminal).title", ["title": "read title"])
        drop(rig, "block_event", session: "session:1", block: "block:1a", name: "program_status_changed")
        let out = await eventually { rig.fake.count("\(Self.terminal).program_status") == 1 }
        XCTAssertTrue(out, "the read has left")

        // Newer than what the read will answer (still "working").
        rig.fake.send(session: "session:1", event: "block_event", [
            "block_id": "block:1a", "name": "program_status_changed",
            "payload": ["id": "claude", "record": ["id": "claude", "app": "claude", "state": "done"] as JSONObject] as JSONObject,
        ])
        let done = await eventually { rig.server.meta["block:1a"]?.topStatus?.state == "done" && rig.server.meta["block:1a"]?.title == "read title" }
        XCTAssertTrue(done, "the live status shows, and the title comes from the read")
        try? await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(rig.server.meta["block:1a"]?.topStatus?.state, "done", "the read's older answer never replaced it")
        XCTAssertEqual(rig.fake.count("\(Self.terminal).program_status"), 1)
    }

    func testOnlyAnUnknownDroppedTypeReadsEverythingOnce() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        drop(rig, "an_event_from_the_future")
        drop(rig, "another_one")
        let synced = await eventually { rig.fake.count("session.bootstrap") == 1 && rig.fake.count("client.keymap") == 1 }
        XCTAssertTrue(synced)
        await quiet()
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 1, "one full sync for the burst")
    }

    func testAnUnknownLiveEventIsIgnored() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        let before = snapshot(rig.server)
        rig.fake.send(event: "an_event_from_the_future", ["anything": [1, 2, 3]])
        rig.fake.send(session: "session:1", event: "a_session_event_from_the_future", ["x": 1])
        rig.fake.send(session: "session:1", event: "block_event",
                      ["block_id": "block:1a", "name": "a_block_event_from_the_future", "payload": ["y": 2] as JSONObject])
        rig.fake.send(event: "client_prompt_ended", ["call_id": "call:none", "reason": "a_future_reason"])
        await quiet()
        XCTAssertEqual(rig.fake.requests.map(\.method), [])
        XCTAssertEqual(snapshot(rig.server), before)
        XCTAssertEqual(rig.server.phase, .online)
    }

    // MARK: Prompts

    private func prompt(_ id: String, kind: String = "input", action: String? = "dev_layout") -> JSONObject {
        var p: JSONObject = ["call_id": id, "timeout_ms": 120_000, "prompt": ["kind": kind, "title": "Branch name"] as JSONObject]
        if let action { p["action"] = action }
        return p
    }

    /// With nobody registered, every prompt is declined, at any revision: a server shouldn't
    /// send one below 17, but one that does must not be left waiting on this app.
    func testEveryPromptIsDeclinedAtEveryRevision() async throws {
        for revision in [nil, 13, 16, 17, 18] as [Int?] {
            let rig = try await Rig(revision: revision)
            await rig.connect()
            rig.fake.forget()
            rig.fake.send(event: "client_prompt_requested", prompt("call:1"))
            rig.fake.send(event: "client_prompt_requested", prompt("call:2", kind: "pick", action: nil))
            let declined = await eventually { rig.fake.count("client.reply") == 2 }
            XCTAssertTrue(declined, "revision \(String(describing: revision))")
            let replies = rig.fake.calls("client.reply")
            XCTAssertEqual(replies.map { $0.str("call_id") }, ["call:1", "call:2"])
            for r in replies {
                XCTAssertEqual(r.obj("error")?.str("code"), "not_supported")
                XCTAssertNil(r["result"])
            }
            XCTAssertEqual(Set(rig.fake.requests.map(\.method)), ["client.reply"], "and nothing else is read")
            rig.stop()
        }
    }

    /// The decline is on its way before the event's handler returns: this test never lets the
    /// main actor run another turn between the event and the check.
    func testAPromptIsDeclinedWithinTheTurnItArrivesIn() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        rig.server.handle(event: ["type": "client_prompt_requested", "payload": prompt("call:now")])
        // No await from here: only the socket's own queue can deliver it.
        holdTheMainActor(seconds: 3) { rig.fake.count("client.reply") > 0 }
        XCTAssertEqual(rig.fake.calls("client.reply").first?.str("call_id"), "call:now")
        XCTAssertEqual(rig.fake.calls("client.reply").first?.obj("error")?.str("code"), "not_supported")
    }

    func testARegisteredHandlerTakesAPromptAndTheRestAreDeclined() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        var seen: [PromptRequest] = []
        var ended: [String] = []
        rig.server.prompts.onPrompt = { p in
            seen.append(p)
            return p.action == "mine"
        }
        rig.server.prompts.onPromptEnded = { id, reason in ended.append("\(id) \(reason)") }

        rig.fake.send(event: "client_prompt_requested", prompt("call:mine", action: "mine"))
        rig.fake.send(event: "client_prompt_requested", prompt("call:other", action: "other"))
        rig.fake.send(event: "client_prompt_requested", prompt("call:future", kind: "color_wheel", action: "mine"))
        rig.fake.send(event: "client_prompt_requested", ["timeout_ms": 5])
        rig.fake.send(event: "client_prompt_ended", ["call_id": "call:mine", "reason": "answered"])
        let done = await eventually { rig.fake.count("client.reply") == 2 && ended.count == 1 }
        XCTAssertTrue(done)
        await quiet()
        XCTAssertEqual(rig.fake.calls("client.reply").map { $0.str("call_id") }, ["call:other", "call:future"],
                       "the taken prompt gets no decline; a kind this build can't show always does")
        XCTAssertEqual(seen.map(\.callID), ["call:mine", "call:other"], "the handler never sees an unknown kind")
        XCTAssertEqual(seen.first?.connectionSerial, rig.server.connectionSerial)
        XCTAssertEqual(seen.first?.timeoutMS, 120_000)
        XCTAssertEqual(ended, ["call:mine answered"])
    }

    // MARK: Close 1008

    func testAServerThatRefusesTheRevisionShowsWhichSideToUpdateAndStops() async throws {
        let cases: [(String, ConnectionProblem.Kind, String)] = [
            ("no common API revision: server speaks 0 to 5, client needs 13 to 18; update the server", .updateServer, "Update Rex on Desk"),
            ("no common API revision: server speaks 19 to 24, client needs 0 to 18; update the client", .updateApp, "Update \(Brand.appName)"),
            ("no common API revision: nothing in common", .notAllowed, "Desk didn't let this \(DeviceWord.current) in"),
        ]
        for (reason, kind, title) in cases {
            let rig = try await Rig(revision: 18)
            rig.fake.refuse(code: 1008, reason: reason)
            rig.server.start()
            let shown = await eventually { rig.server.phase.problem != nil }
            XCTAssertTrue(shown)
            XCTAssertEqual(rig.server.phase.problem?.kind, kind, reason)
            XCTAssertEqual(OfflineCopy.of(kind, server: "Desk", address: "").title, title)
            XCTAssertTrue(rig.server.control.retryStopped)
            try? await Task.sleep(for: .milliseconds(2500))
            XCTAssertEqual(rig.fake.helloCount, 1, "no retry until the user asks: \(reason)")

            // A change of network doesn't start it again either.
            rig.server.networkChanged()
            try? await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(rig.fake.helloCount, 1)

            // Try Again, after Rex was updated: it connects.
            rig.fake.acceptAgain()
            rig.server.retryNow()
            let back = await eventually { rig.server.phase == .online }
            XCTAssertTrue(back, reason)
            XCTAssertEqual(rig.fake.helloCount, 2)
            rig.stop()
        }
    }

    func testEventBacklogExceededReconnectsAndReadsEverythingAgain() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        XCTAssertEqual(rig.fake.count("session.bootstrap"), 1)

        rig.fake.close(code: 1008, reason: "event backlog exceeded")
        let back = await eventually { rig.server.connectionSerial == 2 && rig.fake.count("session.bootstrap") == 2 }
        XCTAssertTrue(back, "the phone fell behind: it connects again by itself, as for any drop")
        await rig.settle(keymapLoads: 2)
        XCTAssertEqual(rig.server.phase, .online)
        XCTAssertFalse(rig.server.control.retryStopped)
        XCTAssertEqual(rig.fake.helloCount, 2)
    }

    func testTheUpdateProblemsAreDecisiveAndWorded() {
        func failure(_ reason: String?) -> ConnectionFailure {
            ConnectionFailure(domain: NSPOSIXErrorDomain, code: 57, message: "closed", closeCode: 1008, closeReason: reason)
        }
        let net = NetworkSnapshot(reachable: true, onPrivateNetwork: true)
        XCTAssertEqual(ConnectionProblem.classify(failure("no common API revision: a; update the server"), network: net).kind, .updateServer)
        XCTAssertEqual(ConnectionProblem.classify(failure("no common API revision: a; update the client"), network: net).kind, .updateApp)
        // Today's reading of 1008 for everything else.
        XCTAssertEqual(ConnectionProblem.classify(failure("event backlog exceeded"), network: net).kind, .notAllowed)
        XCTAssertEqual(ConnectionProblem.classify(failure(nil), network: net).kind, .notAllowed)
        XCTAssertTrue(ConnectionProblem.Kind.updateServer.isDecisive && ConnectionProblem.Kind.updateApp.isDecisive)
        XCTAssertEqual(OfflineCopy.of(.updateServer, server: "Studio", address: "").title, "Update Rex on Studio")
        XCTAssertEqual(OfflineCopy.short(.updateServer), "Update Rex")
        XCTAssertEqual(OfflineCopy.short(.updateApp), "Update \(Brand.appName)")
        XCTAssertNil(OfflineAction.secondary(for: .updateServer))
    }

    // MARK: A sync's reads: all at once on a fast link, in turns on a slow one

    private static let metaReads = ["program_status", "title", "process"]

    /// Reads of status, title and process the fake has seen.
    private func metaCount(_ rig: Rig) -> Int {
        Self.metaReads.reduce(0) { $0 + rig.fake.count("\(Self.terminal).\($1)") }
    }

    /// Eight sessions of two panes, connected on Wi-Fi, with every read slow enough to overlap.
    private func eightSessions() async throws -> Rig {
        let rig = try await Rig(revision: 18)
        rig.setSessions((1...8).map { "session:\($0)" })
        rig.server.shownSession = { "session:6" }
        for m in Self.metaReads { rig.fake.delay("\(Self.terminal).\(m)", seconds: 0.03) }
        rig.fake.delay("session.attach", seconds: 0.03)
        await rig.connect()
        // The sync of the connect is over, however long it took: a sync asked for while one
        // is under way only marks that one to run again, and reads nothing itself.
        _ = await eventually { !rig.server.syncing }
        return rig
    }

    /// On Wi-Fi a sync is as it always was: 8 attaches in one turn, then 48 reads in one turn,
    /// and nothing goes through the gate.
    func testOnWiFiASyncGoesThroughNoGate() async throws {
        let rig = try await eightSessions()
        defer { rig.stop() }
        XCTAssertFalse(rig.server.gatesSync)
        XCTAssertEqual(rig.server.syncCalls.total, 0, "no read waited a turn")
        XCTAssertEqual(rig.server.syncCalls.peak, 0)
        XCTAssertEqual(rig.fake.count("session.attach"), 8)
        XCTAssertEqual(metaCount(rig), 48)
        XCTAssertEqual(rig.server.views.count, 8)
    }

    /// On a slow link the reads take turns, sixteen at most, the session on screen first, and every read is
    /// still made.
    func testOnASlowLinkASyncsReadsTakeTurnsAndTheSessionOnScreenComesFirst() async throws {
        let rig = try await eightSessions()
        defer { rig.stop() }
        rig.on3G()
        XCTAssertEqual(rig.server.syncCalls.limit, 4, "the link has shown nothing yet")
        XCTAssertTrue(rig.server.gatesSync)
        rig.fake.forget()
        await rig.server.bootstrap()
        XCTAssertEqual(rig.server.control.callWidth, 16, "no read waited behind the others")
        XCTAssertEqual(rig.server.syncCalls.limit, 16)
        XCTAssertEqual(rig.server.syncCalls.peak, 16, "never more")
        XCTAssertEqual(rig.server.syncCalls.total, 8 + 48)
        XCTAssertEqual(rig.server.syncCalls.inFlight, 0)
        XCTAssertEqual(rig.fake.count("session.attach"), 8)
        XCTAssertEqual(metaCount(rig), 48)
        XCTAssertEqual(rig.fake.calls("session.attach").first?.str("session_id"), "session:6")
        let firstRead = rig.fake.requests.first { $0.method.hasPrefix(Self.terminal) }
        XCTAssertEqual(firstRead?.payload.str("session_id"), "session:6", "its panes' reads come first too")
        XCTAssertEqual(rig.server.views.count, 8)
    }

    /// The path changes while reads wait their turn: the batch goes on as it began, and none
    /// is left waiting.
    func testAChangeOfPathInTheMiddleOfASyncStrandsNoRead() async throws {
        let rig = try await eightSessions()
        defer { rig.stop() }
        rig.on3G()
        rig.fake.forget()
        let server = rig.server
        rig.fake.hold(Self.metaReads.map { "\(Self.terminal).\($0)" })
        let sync = Task { @MainActor in await server.bootstrap() }
        await wait("the first four, with 44 behind them") { self.metaCount(rig) == 4 && rig.server.syncCalls.total == 8 + 5 }
        rig.on3G(false)
        await wait("as many as a fast link takes") { self.metaCount(rig) == 16 }
        rig.fake.release()
        await sync.value
        XCTAssertEqual(metaCount(rig), 48, "every one was made")
        XCTAssertEqual(rig.server.syncCalls.inFlight, 0)
        XCTAssertLessThanOrEqual(rig.server.syncCalls.peak, 16)
        // And back on cellular in the middle of a Wi-Fi sync: that one is not gated either way.
        rig.fake.forget()
        rig.fake.hold(["session.attach"])
        let wifi = Task { @MainActor in await server.bootstrap() }
        await wait("every attach") { rig.fake.count("session.attach") == 8 }
        rig.on3G()
        rig.fake.release()
        await wifi.value
        XCTAssertEqual(rig.fake.count("session.attach"), 8)
        XCTAssertEqual(rig.server.syncCalls.inFlight, 0)
    }

    /// The connection drops while reads wait their turn: they are not sent on the next
    /// connection, whose own sync reads everything again.
    func testReadsThatWaitedOnALostConnectionAreNotSentOnTheNextOne() async throws {
        let rig = try await eightSessions()
        defer { rig.stop() }
        rig.on3G()
        rig.fake.forget()
        let server = rig.server
        rig.fake.hold(Self.metaReads.map { "\(Self.terminal).\($0)" })
        let sync = Task { @MainActor in await server.bootstrap() }
        await wait("the first four, with 44 behind them") { self.metaCount(rig) == 4 && rig.server.syncCalls.total == 8 + 5 }
        rig.fake.dropAll()
        rig.fake.release()
        await sync.value
        _ = await eventually { server.connectionSerial == 2 && server.control.state == .connected }
        // Until the sync that followed is done: the lost one never came to the keymap.
        await rig.settle()
        try? await Task.sleep(for: .milliseconds(300))
        // Each sync on the new connection makes 8 attaches and 48 reads of its own.
        let syncs = (rig.fake.count("session.attach") - 8) / 8
        XCTAssertGreaterThanOrEqual(syncs, 1)
        XCTAssertLessThanOrEqual(metaCount(rig), 4 + 48 * syncs,
                                 "the lost sync's waiting reads were dropped, not sent")
    }

    func testTheSessionOnScreenComesFirstAndTheRestKeepTheirOrder() {
        let items = [("a", 1), ("b", 2), ("c", 3), ("b", 4)]
        XCTAssertEqual(ServerConnection.shownFirst(items, shown: "b") { $0.0 }.map(\.1), [2, 4, 1, 3])
        XCTAssertEqual(ServerConnection.shownFirst(items, shown: nil) { $0.0 }.map(\.1), [1, 2, 3, 4])
        XCTAssertEqual(ServerConnection.shownFirst(items, shown: "gone") { $0.0 }.map(\.1), [1, 2, 3, 4])
    }
}

/// `ServerCapabilities` by itself: what a reconnect keeps and drops, and the probe slots.
@MainActor
final class ServerCapabilitiesTests: XCTestCase {
    private let terminal = "com.superlogical.terminal"
    private var list: JSONObject { ServerEventsTests.creators() }

    func testStartsUnknown() {
        let c = ServerCapabilities()
        XCTAssertEqual(c.revision, 0)
        XCTAssertFalse(c.supports(1))
        XCTAssertTrue(c.supports(0))
        XCTAssertEqual(c.creators, .unknown)
        XCTAssertEqual(c.method("write", creator: terminal, host: nil), .unknown)
        XCTAssertFalse(c.hasFlavor("\(terminal).shell", host: nil), "unknown shows nothing new")
        XCTAssertNil(c.probe(method: "list_dir", host: nil))
    }

    func testAReconnectAtTheSameRevisionKeepsTheListAndDropsTheProbes() {
        let c = ServerCapabilities()
        c.connected(serial: 1, revision: 18, serverRevision: 18, features: [])
        c.status(instance: "i1", hostID: "host-a")
        c.creatorsLoaded(list, serial: 1)
        c.record(method: "list_dir", host: "host-a", .present, serial: 1)
        XCTAssertEqual(c.probe(method: "list_dir", host: "host-a"), true)

        c.connected(serial: 2, revision: 18, serverRevision: 18, features: [])
        XCTAssertEqual(c.method("list_dir", creator: terminal, host: "host-a"), .present, "the list stays, so nothing blinks on a wake")
        XCTAssertNil(c.probe(method: "list_dir", host: "host-a"))
        c.status(instance: "i1", hostID: "host-a")
        XCTAssertNotEqual(c.creators, .unknown)

        // The list read on the old connection arrives late: ignored.
        c.creatorsLoaded(["creators": [JSONObject]()], serial: 1)
        XCTAssertEqual(c.method("list_dir", creator: terminal, host: "host-a"), .present)
        c.record(method: "list_dir", host: "host-a", .absent, serial: 1)
        XCTAssertNil(c.probe(method: "list_dir", host: "host-a"), "so is a probe's late answer")
    }

    func testAnotherRevisionOrAnotherServerProcessDropsTheList() {
        let c = ServerCapabilities()
        c.connected(serial: 1, revision: 18, serverRevision: 18, features: [])
        c.status(instance: "i1", hostID: "host-a")
        c.creatorsLoaded(list, serial: 1)

        c.connected(serial: 2, revision: 13, serverRevision: 13, features: [])
        XCTAssertEqual(c.creators, .unknown, "another revision: the old list says nothing")

        c.creatorsLoaded(list, serial: 2)
        c.connected(serial: 3, revision: 13, serverRevision: 13, features: [])
        XCTAssertNotEqual(c.creators, .unknown)
        c.status(instance: "i2", hostID: "host-a")
        XCTAssertEqual(c.creators, .unknown, "the server restarted, perhaps as another version")
    }

    func testAFailedReadNeverTakesAwayAKnownList() {
        let c = ServerCapabilities()
        c.connected(serial: 1, revision: 18, serverRevision: 18, features: [])
        c.status(instance: "i1", hostID: "host-a")
        c.creatorsLoaded(list, serial: 1)
        XCTAssertFalse(c.needsCreatorRead)

        c.creatorsLoaded(nil, serial: 1)
        XCTAssertEqual(c.method("list_dir", creator: terminal, host: "host-a"), .present, "known stays known")
        XCTAssertNotEqual(c.creators, .failed)
        XCTAssertTrue(c.needsCreatorRead, "and the next sync asks again")

        c.creatorsLoaded(list, serial: 1)
        XCTAssertFalse(c.needsCreatorRead)
        c.creatorReadLost()
        XCTAssertEqual(c.method("list_dir", creator: terminal, host: "host-a"), .present)
        XCTAssertTrue(c.needsCreatorRead)
    }

    func testTheListIsReadOncePerServerProcessAndRevision() {
        let c = ServerCapabilities()
        XCTAssertTrue(c.needsCreatorRead)
        c.connected(serial: 1, revision: 18, serverRevision: 18, features: [])
        c.status(instance: "i1", hostID: "host-a")
        XCTAssertTrue(c.needsCreatorRead)
        c.creatorsLoaded(list, serial: 1)
        XCTAssertFalse(c.needsCreatorRead)

        // A resync, then a reconnect to the same process at the same revision.
        c.status(instance: "i1", hostID: "host-a")
        XCTAssertFalse(c.needsCreatorRead)
        c.connected(serial: 2, revision: 18, serverRevision: 18, features: [])
        c.status(instance: "i1", hostID: "host-a")
        XCTAssertFalse(c.needsCreatorRead)

        // Another revision, then another process.
        c.connected(serial: 3, revision: 13, serverRevision: 13, features: [])
        c.status(instance: "i1", hostID: "host-a")
        XCTAssertTrue(c.needsCreatorRead)
        c.creatorsLoaded(list, serial: 3)
        XCTAssertFalse(c.needsCreatorRead)
        c.connected(serial: 4, revision: 13, serverRevision: 13, features: [])
        c.status(instance: "i2", hostID: "host-a")
        XCTAssertTrue(c.needsCreatorRead)

        // A server too old for the list: its error is the answer, and is not asked for again.
        c.creatorsLoaded(nil, serial: 4)
        XCTAssertEqual(c.creators, .failed)
        XCTAssertFalse(c.needsCreatorRead)
        c.status(instance: "i2", hostID: "host-a")
        XCTAssertFalse(c.needsCreatorRead)
    }

    /// A server that names no process may be another one after any reconnect.
    func testAServerWithoutAnInstanceIsReadOncePerConnection() {
        let c = ServerCapabilities()
        c.connected(serial: 1, revision: 0, serverRevision: 0, features: [])
        c.status(instance: nil, hostID: nil)
        c.creatorsLoaded(list, serial: 1)
        XCTAssertFalse(c.needsCreatorRead)
        c.status(instance: nil, hostID: nil)
        XCTAssertFalse(c.needsCreatorRead, "a resync on the same connection reads nothing")
        c.connected(serial: 2, revision: 0, serverRevision: 0, features: [])
        c.status(instance: nil, hostID: nil)
        XCTAssertTrue(c.needsCreatorRead)
        XCTAssertNotEqual(c.creators, .unknown, "the last list shows until the new one is in")
    }

    func testAFailedReadIsFailedNotAbsent() {
        let c = ServerCapabilities()
        c.connected(serial: 1, revision: 0, serverRevision: 0, features: [])
        c.creatorsLoaded(nil, serial: 1)
        XCTAssertEqual(c.creators, .failed)
        XCTAssertEqual(c.method("upload_begin", creator: terminal, host: nil), .unknown, "the feature probes as it does today")
        XCTAssertEqual(c.event("progress_report", creator: terminal, host: nil), .unknown)
        c.connected(serial: 2, revision: 0, serverRevision: 0, features: [])
        XCTAssertEqual(c.creators, .unknown)
    }

    func testProbeAnswersAndTheRetryRule() {
        let c = ServerCapabilities()
        c.connected(serial: 1, revision: 18, serverRevision: 18, features: [])
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(c.shouldProbe(method: "list_dir", host: "h", now: t0))

        // No answer either way: ask once more, but not for a minute.
        let timeout = RexError(code: "timeout", message: "", status: 504)
        c.record(method: "list_dir", host: "h", error: timeout, targetExists: true, serial: 1, now: t0)
        XCTAssertNil(c.probe(method: "list_dir", host: "h"))
        XCTAssertFalse(c.shouldProbe(method: "list_dir", host: "h", now: t0.addingTimeInterval(59)))
        XCTAssertTrue(c.shouldProbe(method: "list_dir", host: "h", now: t0.addingTimeInterval(60)))
        XCTAssertTrue(c.shouldProbe(method: "list_dir", host: "other", now: t0), "each host has its own slot")

        // The second try has no answer either: that was the last one on this connection.
        let t1 = t0.addingTimeInterval(61)
        c.record(method: "list_dir", host: "h", error: timeout, targetExists: true, serial: 1, now: t1)
        XCTAssertFalse(c.shouldProbe(method: "list_dir", host: "h", now: t1.addingTimeInterval(60)))
        XCTAssertFalse(c.shouldProbe(method: "list_dir", host: "h", now: t1.addingTimeInterval(86_400)), "never a third time")
        XCTAssertTrue(c.shouldProbe(method: "list_dir", host: "other", now: t1), "another host is not held back by it")

        // A new connection starts over.
        c.connected(serial: 2, revision: 18, serverRevision: 18, features: [])
        XCTAssertTrue(c.shouldProbe(method: "list_dir", host: "h", now: t1))
        c.connected(serial: 1, revision: 18, serverRevision: 18, features: [])

        c.record(method: "list_dir", host: "h", error: RexError(code: "method_not_found", message: "", status: 404), targetExists: false, serial: 1)
        XCTAssertEqual(c.probe(method: "list_dir", host: "h"), false)
        XCTAssertFalse(c.shouldProbe(method: "list_dir", host: "h", now: t0.addingTimeInterval(600)))

        // A server from before `method_not_found` says `not_found`: absent only when the target exists.
        c.record(method: "a", host: nil, error: RexError(code: "not_found", message: "", status: 404), targetExists: true, serial: 1)
        XCTAssertEqual(c.probe(method: "a", host: nil), false)
        c.record(method: "b", host: nil, error: RexError(code: "not_found", message: "", status: 404), targetExists: false, serial: 1)
        XCTAssertNil(c.probe(method: "b", host: nil))
        c.record(method: "c", host: nil, error: RexError(code: "revision_too_low", message: "", status: 400), targetExists: false, serial: 1)
        XCTAssertEqual(c.probe(method: "c", host: nil), false)
        c.record(method: "d", host: nil, error: nil, targetExists: true, serial: 1)
        XCTAssertEqual(c.probe(method: "d", host: nil), true)
        c.record(method: "e", host: nil, error: URLError(.timedOut), targetExists: true, serial: 1)
        XCTAssertNil(c.probe(method: "e", host: nil))
    }

    func testEntryPointsThatReadItHearAChange() {
        let c = ServerCapabilities()
        c.connected(serial: 1, revision: 18, serverRevision: 18, features: [])
        let fired = expectation(description: "observed")
        withObservationTracking { _ = c.supports(15) } onChange: { fired.fulfill() }
        c.connected(serial: 2, revision: 13, serverRevision: 13, features: [])
        wait(for: [fired], timeout: 1)

        // The same answer again writes nothing, so nothing redraws.
        let quiet = expectation(description: "not observed")
        quiet.isInverted = true
        withObservationTracking { _ = c.supports(15); _ = c.creators; _ = c.features } onChange: { quiet.fulfill() }
        c.connected(serial: 3, revision: 13, serverRevision: 13, features: [])
        c.status(instance: nil, hostID: nil)
        wait(for: [quiet], timeout: 0.2)
    }
}

/// Waits without giving up the main actor, so nothing queued on it can run meanwhile.
@MainActor
private func holdTheMainActor(seconds: Double, until done: () -> Bool) {
    let end = Date().addingTimeInterval(seconds)
    while !done(), Date() < end { usleep(5000) }
}
