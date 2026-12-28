import Foundation
import RexKit
import XCTest
@testable import Pteron

/// The palette with servers behind it: what it lists, how it keeps its selection across a
/// rebuild, what rebuilds it, the keyboard hold and hand-back, its keys, and every API revision
/// it meets (questions from the phone's own runs included).
@MainActor
final class GoToModelTests: XCTestCase {
    private var models: [AppModel] = []

    private func model() -> AppModel {
        let suite = "goto-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        let m = AppModel(prefs: Prefs(defaults: d), connect: false)
        m.firstSeenWaiting = { [:] }
        models.append(m)
        return m
    }

    private func server(_ m: AppModel, _ name: String = "desk") -> ServerConnection {
        let s = ServerConnection(config: ServerConfig(name: name, url: "https://\(name)-rex.tail1234.ts.net"),
                                 prefs: m.prefs, notifier: m.notifier, deviceID: "a1b2c3d4")
        m.servers.append(s)
        m.questions.attach(s)
        return s
    }

    private static func block(_ id: String) -> JSONObject {
        ["block_id": id, "creator_name": "com.superlogical.terminal", "flavor": "com.superlogical.terminal.shell",
         "host_id": "host-a", "label": "shell"]
    }

    /// Sessions of tabs of blocks; a tab with two blocks is split.
    private func load(_ s: ServerConnection, _ sessions: [(String, [(String, [String])])], online: Bool = true) {
        s.sessions = sessions.map { SessionEntry(id: $0.0, label: $0.0) }
        var views: [String: SessionView] = [:]
        for (sid, tabs) in sessions {
            let windows = tabs.map { wid, blocks -> JSONObject in
                var layout: JSONObject = ["rect": [0, 0, 1, 1], "block_id": blocks[0]]
                if blocks.count == 2 {
                    layout = ["rect": [0, 0, 1, 1], "split": [
                        "split_id": "split:\(wid)", "direction": "horizontal", "ratio": 0.5,
                        "before": ["block_id": blocks[0], "rect": [0, 0, 0.5, 1]],
                        "after": ["block_id": blocks[1], "rect": [0.5, 0, 0.5, 1]],
                    ] as JSONObject]
                }
                return ["window_id": wid, "label": wid, "focused_block_id": blocks[0],
                        "layers": [["kind": "tiled", "layer_id": "l", "bounds": [0, 0, 1, 1],
                                    "blocks": blocks.map(Self.block), "layout": layout] as JSONObject]]
            }
            views[sid] = SessionView(["revision": 1, "session_id": sid, "label": sid, "active_window_id": tabs[0].0,
                                      "windows": windows])
        }
        s.views = views
        s.phase = online ? .online : .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        s.synced = true
    }

    private func copy(_ m: AppModel, target: GoToTarget? = nil) -> GoToSource.Copy {
        var c = GoToSource.Copy()
        GoToSource.places(m.servers, target: target, waiting: [], into: &c, scope: .anything)
        GoToCommands.add(m.servers, target: target, waitingCount: 0, into: &c)
        return c
    }

    private func eventually(_ seconds: Double = 3, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func wait(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

    // MARK: What it lists

    func testOnlyTabsWithSeveralPanesListTheirPanes() {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1"]), ("w2", ["b2", "b3"])])])
        let ids = copy(m).items.map(\.id)
        XCTAssertTrue(ids.contains(.session(s.id, "api")))
        XCTAssertTrue(ids.contains(.tab(s.id, "api", "w1")))
        XCTAssertFalse(ids.contains(.pane(s.id, "api", "w1", "b1")), "a one-pane tab's row covers its pane")
        XCTAssertTrue(ids.contains(.pane(s.id, "api", "w2", "b2")))
        XCTAssertTrue(ids.contains(.pane(s.id, "api", "w2", "b3")))
    }

    func testAnOfflineServerStaysListedAndSaysSo() throws {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1"])])], online: false)
        let tab = try XCTUnwrap(copy(m).items.first { $0.id == .tab(s.id, "api", "w1") })
        XCTAssertTrue(tab.offline)
        XCTAssertTrue(tab.subtitle.hasSuffix("offline"))
        XCTAssertTrue(copy(m).synced.isEmpty, "a down server's recents are kept")
    }

    func testHelperSessionsAreLeftOut() {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1"])]), ("helper", [("w9", ["b9"])])])
        s.hiddenSessions = { ["helper"] }
        XCTAssertFalse(copy(m).items.contains { $0.id == .session(s.id, "helper") })
    }

    func testTwoServersAreToldApartByTheMachine() throws {
        let m = model()
        let a = server(m, "studio"), b = server(m, "laptop")
        load(a, [("api", [("w1", ["b1"])])])
        load(b, [("api", [("w1", ["b1"])])])
        let c = copy(m)
        let sa = try XCTUnwrap(c.items.first { $0.id == .tab(a.id, "api", "w1") })
        let sb = try XCTUnwrap(c.items.first { $0.id == .tab(b.id, "api", "w1") })
        XCTAssertTrue(sa.subtitle.hasPrefix("studio"))
        XCTAssertTrue(sb.subtitle.hasPrefix("laptop"))
    }

    func testWithNoTabNoPaneCommandShows() {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1", "b2"])])])
        let titles = copy(m).items.filter { $0.kind == .command }.map(\.title)
        XCTAssertTrue(titles.contains("Settings…"))
        XCTAssertFalse(titles.contains("Close Pane"))
        XCTAssertFalse(titles.contains("Split Pane Right"))
        // The other two ways into the palette switch its scope; the palette itself is no row.
        XCTAssertTrue(titles.contains("Go to Anything…") && titles.contains("Change Session…"))
        XCTAssertFalse(titles.contains("Command Palette…"))
        XCTAssertFalse(titles.contains { ["Rename Session…", "Close Session", "Next Session", "Close Other Tabs"].contains($0) })
    }

    func testCommandRowsFollowThePaneMenusGate() {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1", "b2"]), ("w2", ["b3"])])])
        let t = GoToTarget(serverID: s.id, sessionID: "api", windowID: "w1", blockID: "b1", canZoom: true)
        // Revision 0: the pane menu hides Arrange's commands, and so does the palette.
        var titles = copy(m, target: t).items.filter { $0.kind == .command }.map(\.title)
        XCTAssertTrue(titles.contains("Close Pane"))
        XCTAssertTrue(titles.contains("Zoom Pane"))
        XCTAssertFalse(titles.contains("Balance Splits"))
        XCTAssertFalse(titles.contains("Close Other Panes"))
        XCTAssertFalse(titles.contains("Move Pane to Tab…"))
        s.capabilities.connected(serial: 1, revision: 18, serverRevision: 18, features: [])
        titles = copy(m, target: t).items.filter { $0.kind == .command }.map(\.title)
        XCTAssertTrue(titles.contains("Balance Splits"))
        XCTAssertTrue(titles.contains("Close Other Panes"))
        XCTAssertTrue(titles.contains("Move Pane to Tab…"))
        // A server that turned out to lack a method: the row goes again.
        s.capabilities.record(method: "session.resize_pane", host: nil, .absent, serial: 1)
        titles = copy(m, target: t).items.filter { $0.kind == .command }.map(\.title)
        XCTAssertFalse(titles.contains("Balance Splits"))
    }

    func testFilesCommandsShowOnlyWhereThePanesHostHasTheirMethod() {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1", "b2"])])])
        let t = GoToTarget(serverID: s.id, sessionID: "api", windowID: "w1", blockID: "b1")
        let all = FilesCommand.allCases.map(\.title)
        func rows(_ target: GoToTarget?) -> [GoToItem] { copy(m, target: target).items.filter { all.contains($0.title) } }
        // Nothing known about the host: no row, exactly as before.
        XCTAssertTrue(rows(t).isEmpty)
        var meta = BlockMeta()
        meta.foreground = "zsh"
        s.meta["b1"] = meta
        // Only list_dir: the browse rows.
        s.capabilities.record(method: FileMethod.listDir.full, host: "host-a", .present, serial: s.capabilities.serial)
        XCTAssertEqual(rows(t).map(\.title), ["Browse Files…", "Insert Path…"])
        // And uploads: the two pickers too.
        s.capabilities.record(method: FileMethod.upload.full, host: "host-a", .present, serial: s.capabilities.serial)
        let four = rows(t)
        XCTAssertEqual(four.map(\.title), ["Browse Files…", "Insert Path…", "Insert File…", "Insert Photo…"])
        XCTAssertTrue(four.allSatisfy { $0.kind == .command && $0.category == "Pane" && $0.dimmed == nil && !$0.destructive })
        XCTAssertEqual(four.map(\.keyLabel), [nil, "⌃⌘I", nil, nil], "the Mac's one default key")
        let c = copy(m, target: t)
        for (item, command) in zip(four, FilesCommand.allCases) {
            XCTAssertEqual(item.id, .command(GoToCommands.appKey(command.action)))
            guard case .files(let run)? = c.runs[item.id] else { return XCTFail(item.title) }
            XCTAssertEqual(run, command)
        }
        // A key bound in the keymap shows on its row.
        s.keymap.apply([KeyBinding(chord: KeyChord(spelling: "ctrl+cmd+i")!, action: "pane.insert_path", args: nil)] + KeyDefaults.resolved)
        XCTAssertEqual(rows(t).first { $0.title == "Insert Path…" }?.keyLabel, "⌃⌘I")
        // A pane running ssh keeps Browse and loses Insert Path.
        meta.foreground = "ssh"
        s.meta["b1"] = meta
        XCTAssertEqual(rows(t).map(\.title), ["Browse Files…", "Insert File…", "Insert Photo…"])
        // Another host of the same server answers for itself; no tab, no rows; offline, no rows.
        XCTAssertFalse(s.offers(.browse, host: "host-b", block: "b1"))
        XCTAssertTrue(rows(nil).isEmpty)
        s.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        XCTAssertTrue(rows(t).isEmpty)
    }

    /// The files rows have words besides their titles: each of them finds Insert Photo… and
    /// Browse Files…, and a word no row has still finds nothing.
    func testFilesCommandsAreFoundByTheirSynonyms() async {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1"])])])
        var meta = BlockMeta()
        meta.foreground = "zsh"
        s.meta["b1"] = meta
        for method in [FileMethod.listDir, .upload] {
            s.capabilities.record(method: method.full, host: "host-a", .present, serial: s.capabilities.serial)
        }
        let t = GoToTarget(serverID: s.id, sessionID: "api", windowID: "w1", blockID: "b1")
        let items = copy(m, target: t).items
        let searcher = GoToSearcher()
        await searcher.load(items)
        for word in ["image", "photo", "picture", "screenshot", "attach", "upload", "file", "send"] {
            let titles = await searcher.search(word, scope: .commands, boosts: [:]).map { items[$0.index].title }
            XCTAssertTrue(titles.contains("Insert Photo…"), word)
            XCTAssertTrue(titles.contains("Browse Files…"), word)
        }
        let none = await searcher.search("zebra", scope: .commands, boosts: [:])
        XCTAssertTrue(none.isEmpty)
    }

    func testBlockActionsShowOnlyWhereTheCreatorListsThem() {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1"])])])
        let t = GoToTarget(serverID: s.id, sessionID: "api", windowID: "w1", blockID: "b1")
        func titles() -> [String] { copy(m, target: t).items.filter { $0.kind == .command }.map(\.title) }
        XCTAssertFalse(titles().contains("Clear Terminal"), "an unknown creator list hides them")
        s.capabilities.connected(serial: 1, revision: 18, serverRevision: 18, features: [])
        s.capabilities.status(instance: "i", hostID: "host-a")
        s.capabilities.creatorsLoaded(["creators": [["name": "com.superlogical.terminal", "host_id": "host-a",
                                                     "api": ["methods": ["clear": [:], "write": [:]]]] as JSONObject]],
                                      serial: 1)
        XCTAssertTrue(titles().contains("Clear Terminal"))
        XCTAssertFalse(titles().contains("Reset Terminal"))
        XCTAssertEqual(copy(m, target: t).items.first { $0.title == "Clear Terminal" }?.destructive, true)
    }

    /// Next Agent has a row only while it has a stop, and Jump to Waiting then has one too.
    func testNextAgentShowsWhileItHasAStop() throws {
        let m = model()
        let s = agents(m)
        func titles(waiting: Int, next: Bool) -> [String] {
            var c = GoToSource.Copy()
            GoToCommands.add(m.servers, target: nil, waitingCount: waiting, nextAgent: next, into: &c)
            return c.items.map(\.title).filter { $0 == "Next Agent" || $0 == "Jump to Waiting" }
        }
        XCTAssertEqual(titles(waiting: 0, next: false), [])
        XCTAssertEqual(titles(waiting: 1, next: false), ["Jump to Waiting"])
        XCTAssertEqual(titles(waiting: 0, next: true), ["Jump to Waiting", "Next Agent"])
        XCTAssertEqual(NextAgent.stops(m.front).map(\.id), ["b1"])
        guard case .command(let c)? = AppAction.resolve("client.agents.next", nil) else { return XCTFail("no action") }
        XCTAssertEqual(c, .nextAgent)
        XCTAssertFalse(c.isWindowCommand)
        _ = s
    }

    func testCopyModeShowsDimmedOnlyWhereTheKeymapBindsIt() throws {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1"])])])
        XCTAssertFalse(copy(m).items.contains { $0.title.contains("Copy Mode") })
        s.keymap.apply([KeyBinding(chord: KeyChord(spelling: "shift+cmd+c")!, action: "pane.copy_mode.enter", args: nil)] + KeyDefaults.resolved)
        let row = try XCTUnwrap(copy(m).items.first { $0.title == "Enter Copy Mode" })
        XCTAssertEqual(row.dimmed, GoToCommands.copyModeNote)
    }

    // MARK: The Mac's palette

    private func commands(_ m: AppModel, target: GoToTarget?, pane: GoToPaneState = .init(),
                          navigation: NavigationStyle = .sidebar) -> GoToSource.Copy {
        var c = GoToSource.Copy()
        GoToCommands.add(m.servers, target: target, waitingCount: 0, navigation: navigation, pane: pane, into: &c)
        return c
    }

    /// The empty commands list keeps the Mac's groups in the Mac's order, and each group's rows
    /// in the Mac's order.
    func testCommandsFollowTheMacsGroupsAndOrder() throws {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1", "b2"]), ("w2", ["b3"])]), ("web", [("w3", ["b4"])])])
        s.capabilities.connected(serial: 1, revision: 18, serverRevision: 18, features: [])
        let t = GoToTarget(serverID: s.id, sessionID: "api", windowID: "w1", blockID: "b1", canZoom: true)
        let items = commands(m, target: t).items
        let sections = GoToRanker.empty(items, scope: .commands, waiting: [], recents: [])
        let headers = sections.compactMap(\.header)
        let mac = MacPalette.groups.map(\.category)
        XCTAssertEqual(headers, ["App", "Session", "Computer", "Tab", "Pane", "Find", "View"])
        XCTAssertEqual(headers.map { mac.firstIndex(of: $0)! }, headers.map { mac.firstIndex(of: $0)! }.sorted())
        let session = try XCTUnwrap(sections.first { $0.header == "Session" }).indices.map { items[$0].title }
        XCTAssertEqual(session, ["New Session", "Change Session…", "Next Session", "Rename Session…", "Close Session"],
                       "no Previous Session from the first session")
        let pane = try XCTUnwrap(sections.first { $0.header == "Pane" }).indices.map { items[$0].title }
        XCTAssertEqual(Array(pane.prefix(5)), ["Split Pane Left", "Split Pane Right", "Split Pane Up", "Split Pane Down",
                                               "Split Pane Best Fit"])
        let ranks = pane.compactMap { title in KeyActions.all.last { $0.title == title }.flatMap { MacPalette.rank($0.name) } }
        XCTAssertEqual(ranks, ranks.sorted())
    }

    /// Each row shows the key that runs it, from the keymap; a binding with fixed arguments is a
    /// row of its own with its key.
    func testRowsShowTheirKeysAndBindingsWithArgumentsGetRows() throws {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1"]), ("w2", ["b2"])])])
        let t = GoToTarget(serverID: s.id, sessionID: "api", windowID: "w1", blockID: "b1")
        let items = commands(m, target: t).items
        func row(_ title: String) throws -> GoToItem { try XCTUnwrap(items.first { $0.title == title }, title) }
        XCTAssertEqual(try row("New Session").keyLabel, "⌘N")
        XCTAssertEqual(try row("Split Pane Left").keyLabel, "⇧⌘←")
        XCTAssertEqual(try row("Split Pane Best Fit").keyLabel, "⌘↩")
        XCTAssertEqual(try row("Jump to Previous Prompt").keyLabel, "⌘↑")
        XCTAssertEqual(try row("Go to Anything…").keyLabel, "⌘P")
        XCTAssertNil(try row("Rename Session…").keyLabel, "the Mac binds no key to it")
        // ⌘1 and ⌘2 for the two tabs, ⌘9 for the last; no row for a tab that isn't there.
        XCTAssertEqual(try row("Go to Tab 1").keyLabel, "⌘1")
        XCTAssertEqual(try row("Go to Last Tab").keyLabel, "⌘9")
        XCTAssertFalse(items.contains { $0.title == "Go to Tab 3" })
        let tabs = items.filter { $0.title.hasPrefix("Go to") && $0.title.hasSuffix("Tab") || $0.title.hasPrefix("Go to Tab") }
            .sorted { $0.order < $1.order }.map(\.title)
        XCTAssertEqual(tabs, ["Go to Tab 1", "Go to Tab 2", "Go to Last Tab"])
        let shell = items.filter { $0.title.hasPrefix("Move") && $0.title.contains("Line") || $0.title == "Delete to Line Start" }
            .sorted { $0.order < $1.order }.map(\.title)
        XCTAssertEqual(shell, ["Delete to Line Start", "Move to Line Start", "Move to Line End"])
        // The keys the Mac sends to the shell.
        let line = try row("Delete to Line Start")
        XCTAssertEqual(line.keyLabel, "⌘⌫")
        guard case .pane(.sendKey(let chord))? = commands(m, target: t).runs[line.id] else { return XCTFail("runs in the pane") }
        XCTAssertEqual(chord.spelling, "ctrl+u")
        // A key the user's init.lua binds to the same thing shows on the row too.
        s.keymap.apply([KeyBinding(chord: KeyChord(spelling: "ctrl+cmd+d")!, action: "pane.split", args: ["direction": "right"])]
                       + KeyDefaults.resolved)
        XCTAssertEqual(commands(m, target: t).items.first { $0.title == "Split Pane Right" }?.keyLabel,
                       KeyLabel.for(action: "pane.split.right", in: s.keymap), "the key bound by name, as the pane menu shows it")
        XCTAssertEqual(commands(m, target: t).items.filter { $0.title == "Split Pane Right" }.count, 1)
    }

    /// The pane's own actions show only where they'd do something: Copy from Pane with text
    /// selected, Find Next with find open.
    func testPaneActionsFollowThePanesState() {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1"])])])
        let t = GoToTarget(serverID: s.id, sessionID: "api", windowID: "w1", blockID: "b1")
        func titles(_ p: GoToPaneState) -> [String] { commands(m, target: t, pane: p).items.map(\.title) }
        let plain = titles(.init())
        for title in ["Paste into Pane", "Select All in Pane", "Scroll Page Up", "Jump to Next Prompt", "Find…"] {
            XCTAssertTrue(plain.contains(title), title)
        }
        XCTAssertFalse(plain.contains("Copy from Pane"))
        XCTAssertFalse(plain.contains("Find Next"))
        XCTAssertTrue(titles(.init(hasSelection: true)).contains("Copy from Pane"))
        XCTAssertTrue(titles(.init(findOpen: true)).contains("Find Next"))
        XCTAssertTrue(titles(.init(findOpen: true)).contains("Find Previous"))
        XCTAssertFalse(commands(m, target: nil).items.contains { $0.title == "Paste into Pane" }, "no pane, no row")
    }

    /// Next and Previous Session go through the sessions as the sidebar lists them, across
    /// computers, and stop at either end.
    func testSessionRowsAndTheirNeighbors() {
        let m = model()
        let a = server(m, "studio"), b = server(m, "laptop")
        load(a, [("api", [("w1", ["b1"])]), ("web", [("w2", ["b2"]), ("w3", ["b3"])])])
        load(b, [("ops", [("w9", ["b9"])])])
        let web = Selection(serverID: a.id, sessionID: "web", windowID: "w2")
        XCTAssertEqual(SessionNav.neighbor(m.servers, from: web, by: 1), Selection(serverID: b.id, sessionID: "ops", windowID: "w9"))
        XCTAssertEqual(SessionNav.neighbor(m.servers, from: web, by: -1), Selection(serverID: a.id, sessionID: "api", windowID: "w1"))
        XCTAssertNil(SessionNav.neighbor(m.servers, from: Selection(serverID: b.id, sessionID: "ops", windowID: "w9"), by: 1))
        let t = GoToTarget(serverID: a.id, sessionID: "web", windowID: "w2", blockID: "b2")
        let titles = commands(m, target: t).items.map(\.title)
        XCTAssertTrue(titles.contains("Next Session") && titles.contains("Previous Session"))
        XCTAssertTrue(titles.contains("Close Other Tabs"))
        XCTAssertEqual(commands(m, target: t).items.first { $0.title == "Close Session" }?.destructive, true)
        let one = GoToTarget(serverID: a.id, sessionID: "api", windowID: "w1", blockID: "b1")
        XCTAssertFalse(commands(m, target: one).items.contains { $0.title == "Close Other Tabs" }, "one tab: nothing else to close")
        // Tab mode has no sidebar: no Show/Hide Sidebar row.
        XCTAssertFalse(commands(m, target: t, navigation: .tabs).items.contains { $0.title == "Show/Hide Sidebar" })
    }

    // MARK: Session state

    private func agent(_ s: ServerConnection, _ block: String, _ state: String, why: String? = nil) {
        var o: JSONObject = ["id": "claude", "app": "claude", "state": state]
        if let why { o["kind"] = why }
        var meta = BlockMeta()
        meta.statuses = ["claude": ProgramStatus(o)]
        s.meta[block] = meta
    }

    /// Three sessions: api waits for a permission and works, web has an error, ops is idle.
    private func agents(_ m: AppModel) -> ServerConnection {
        let s = server(m)
        load(s, [("api", [("w1", ["b1"]), ("w2", ["b2"])]), ("web", [("w3", ["b3"])]), ("ops", [("w4", ["b4"])])])
        agent(s, "b1", "blocked", why: "permission")
        agent(s, "b2", "working")
        agent(s, "b3", "error")
        s.agentsWereRead()
        return s
    }

    func testASessionRowSaysItsAgentsState() throws {
        let m = model()
        let s = agents(m)
        let items = copy(m).items
        let api = try XCTUnwrap(items.first { $0.id == .session(s.id, "api") })
        XCTAssertEqual(api.subtitle, "2 tabs · Needs your permission")
        XCTAssertEqual(api.state, SessionState(top: "blocked", waiting: 1, why: "permission"))
        let web = try XCTUnwrap(items.first { $0.id == .session(s.id, "web") })
        XCTAssertEqual(web.subtitle, "1 tab · Error")
        let ops = try XCTUnwrap(items.first { $0.id == .session(s.id, "ops") })
        XCTAssertEqual(ops.subtitle, "1 tab")
        XCTAssertEqual(ops.state, SessionState(), "idle: a slot with nothing in it")
        XCTAssertNil(items.first { $0.id == .tab(s.id, "api", "w1") }?.state, "tabs keep their own live badge")
        // Two waiting: counted.
        agent(s, "b2", "blocked", why: "permission")
        s.agentsWereRead()
        XCTAssertEqual(copy(m).items.first { $0.id == .session(s.id, "api") }?.subtitle, "2 tabs · 2 waiting")
    }

    func testASessionsStateShowsOnlyWhileItIsKnown() throws {
        let m = model()
        let s = agents(m)
        func api() -> GoToItem? { copy(m).items.first { $0.id == .session(s.id, "api") } }
        s.waking = true
        XCTAssertNil(api()?.state)
        XCTAssertEqual(api()?.subtitle, "2 tabs")
        s.waking = false
        s.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        XCTAssertNil(api()?.state)
        XCTAssertEqual(api()?.subtitle, "2 tabs · offline")
        s.phase = .online
        s.synced = false
        XCTAssertNil(api()?.state)
        s.synced = true
        s.control.onStateChange?(.connecting)
        XCTAssertNil(api()?.state, "after a connect starts, until the agents are read")
        s.agentsWereRead()
        XCTAssertEqual(api()?.subtitle, "2 tabs · Needs your permission")
    }

    /// The state adds no input to the ranking: the same items in the same order, waiting as
    /// before, known or not.
    func testTheStateLeavesTheRankingAsItWas() {
        let m = model()
        let s = agents(m)
        func ranked() -> [String] {
            copy(m).items.filter { $0.kind != .command }.map { "\($0.id) \($0.order) \($0.waiting) \($0.offline) \($0.current)" }
        }
        let known = ranked()
        s.waking = true
        XCTAssertEqual(ranked(), known)
    }

    /// Change Session, Go to Anything and Move Tab to Session draw a session's row the same:
    /// its badge and its words.
    func testEveryScopeDrawsASessionsStateTheSame() async throws {
        let m = model()
        let s = agents(m)
        let sessions = try open(m, .sessions)
        let row = try XCTUnwrap(sessions.rows.first { $0.id == .session(s.id, "api") })
        XCTAssertEqual(row.badge, .session(state: "blocked"))
        XCTAssertEqual(row.subtitle, "2 tabs · Needs your permission")
        XCTAssertEqual(sessions.rows.first { $0.id == .session(s.id, "ops") }?.badge, .session(state: nil))
        m.front.palette.close()

        let anything = try open(m)
        anything.setQuery("api")
        let found = await eventually { anything.rows.contains { $0.id == .session(s.id, "api") } }
        XCTAssertTrue(found)
        let a = try XCTUnwrap(anything.rows.first { $0.id == .session(s.id, "api") })
        XCTAssertEqual(a.badge, row.badge)
        XCTAssertEqual(a.subtitle, row.subtitle)
        m.front.palette.close()

        let move = try open(m, .moveTab(server: s.id, from: "web"),
                            target: GoToTarget(serverID: s.id, sessionID: "web", windowID: "w3", blockID: "b3"))
        let listed = await eventually { move.rows.contains { $0.id == .session(s.id, "api") } }
        XCTAssertTrue(listed)
        let mv = try XCTUnwrap(move.rows.first { $0.id == .session(s.id, "api") })
        XCTAssertEqual(mv.badge, row.badge)
        XCTAssertEqual(mv.subtitle, row.subtitle)
    }

    /// An open palette follows the state: when the agents' states stop or start being known
    /// with the agents unchanged, and when only a reason changes.
    func testAnOpenPaletteFollowsTheState() async throws {
        let m = model()
        let s = agents(m)
        let p = try open(m, .sessions)
        func api() -> GoToModel.Row? { p.rows.first { $0.id == .session(s.id, "api") } }
        XCTAssertEqual(api()?.badge, .session(state: "blocked"))
        s.control.onStateChange?(.connecting)
        let hidden = await eventually { self.rowState(api()) == .some(nil) }
        XCTAssertTrue(hidden, "a connect that starts hides it: \(String(describing: api()))")
        s.agentsWereRead()
        let back = await eventually { self.rowState(api()) == "blocked" }
        XCTAssertTrue(back)

        agent(s, "b1", "blocked", why: "question")
        let asked = await eventually { api()?.subtitle == "2 tabs · Has a question" }
        XCTAssertTrue(asked, "a reason alone reaches the open palette: \(String(describing: api()?.subtitle))")
    }

    /// A pane whose statuses weren't read after a connect is left out of its session's state,
    /// and an open palette follows when they are read.
    func testAPaneNotReadSinceTheConnectIsLeftOut() async throws {
        let m = model()
        let s = agents(m)
        s.control.onStateChange?(.connecting)
        s.statusesNotApplied("b1")
        s.agentsWereRead()
        XCTAssertEqual(s.unreadStates, ["b1"])
        let p = try open(m, .sessions)
        func api() -> GoToModel.Row? { p.rows.first { $0.id == .session(s.id, "api") } }
        XCTAssertEqual(api()?.subtitle, "2 tabs · Working", "b1's old permission isn't shown")
        s.statusesApplied("b1")
        let back = await eventually { api()?.subtitle == "2 tabs · Needs your permission" }
        XCTAssertTrue(back, "\(String(describing: api()?.subtitle))")
    }

    /// The badge's state of a session row; nil when there's no row.
    private func rowState(_ row: GoToModel.Row?) -> String?? {
        guard case .session(let state)? = row?.badge else { return nil }
        return .some(state)
    }

    // MARK: Navigate Back and Forward

    /// The rows show only where there is somewhere to go, with the Mac's keys, ⌥⌘[ and ⌥⌘].
    func testNavigateRowsShowWithSomewhereToGoAndTheMacsKeys() throws {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1"])])])
        let t = GoToTarget(serverID: s.id, sessionID: "api", windowID: "w1", blockID: "b1")
        func rows(_ h: NavAvailability) -> [GoToItem] {
            var c = GoToSource.Copy()
            GoToCommands.add(m.servers, target: t, waitingCount: 0, history: h, into: &c)
            return c.items.filter { $0.title.hasPrefix("Navigate") }
        }
        XCTAssertEqual(rows(.init()).map(\.title), [])
        XCTAssertEqual(rows(.init(back: true)).map(\.title), ["Navigate Back"])
        let both = rows(.init(back: true, forward: true)).sorted { $0.order < $1.order }
        XCTAssertEqual(both.map(\.title), ["Navigate Back", "Navigate Forward"])
        XCTAssertEqual(both.map(\.keyLabel), ["⌥⌘[", "⌥⌘]"])
        XCTAssertEqual(both.map(\.category), ["Pane", "Pane"])
        // In the Mac's place: after Focus Previous Pane.
        XCTAssertGreaterThan(both[0].order, GoToCommands.macOrder("pane.focus_previous"))
        XCTAssertEqual(AppAction.resolve("client.navigate.back", nil).map { "\($0)" }, "\(AppAction.command(.navigateBack))")
    }

    /// Back and Forward retrace the tabs and panes the phone showed, across computers, and the
    /// rows follow.
    func testNavigateRetracesThePhonesOwnPlaces() async throws {
        let m = model()
        let a = server(m, "studio"), b = server(m, "laptop")
        load(a, [("api", [("w1", ["b1", "b2"]), ("w2", ["b3"])])])
        load(b, [("ops", [("w9", ["b9"])])])
        m.front.select(a, session: "api", window: "w1", block: "b1")
        await settleVisits()
        m.focusedPane["w1"] = "b2"
        await settleVisits()
        m.front.select(b, session: "ops", window: "w9")
        await settleVisits()
        XCTAssertTrue(m.front.canNavigate(back: true))
        XCTAssertFalse(m.front.canNavigate(back: false))

        XCTAssertTrue(m.front.navigate(back: true))
        XCTAssertEqual(m.front.openRequest?.selection, Selection(serverID: a.id, sessionID: "api", windowID: "w1"))
        XCTAssertEqual(m.focusedPane["w1"], "b2")
        m.front.select(a, session: "api", window: "w1")
        await settleVisits()
        XCTAssertTrue(m.front.navigate(back: true))
        XCTAssertEqual(m.focusedPane["w1"], "b1")
        await settleVisits()
        XCTAssertFalse(m.front.navigate(back: true), "nothing before the first place")
        XCTAssertTrue(m.front.canNavigate(back: false))
        XCTAssertTrue(m.front.navigate(back: false))
        XCTAssertEqual(m.focusedPane["w1"], "b2")
        XCTAssertTrue(m.front.navigate(back: false))
        XCTAssertEqual(m.front.openRequest?.selection, Selection(serverID: b.id, sessionID: "ops", windowID: "w9"))

        // A pane that closed is passed over.
        load(a, [("api", [("w1", ["b1"]), ("w2", ["b3"])])])
        XCTAssertTrue(m.front.navigate(back: true))
        XCTAssertEqual(m.focusedPane["w1"], "b1")
    }

    /// Undo Close shows where the computer can undo (revision 20), with the Mac's ⇧⌘T.
    func testUndoCloseShowsFromRevision20WithTheMacsKey() throws {
        let m = model()
        let s = server(m)
        load(s, [("api", [("w1", ["b1"])])])
        let t = GoToTarget(serverID: s.id, sessionID: "api", windowID: "w1", blockID: "b1")
        for (revision, shows) in [(13, false), (19, false), (20, true), (24, true), (33, true), (47, true)] {
            s.capabilities.connected(serial: revision, revision: revision, serverRevision: revision, features: [])
            let row = commands(m, target: t).items.first { $0.title == "Undo Close" }
            XCTAssertEqual(row != nil, shows, "revision \(revision)")
            if shows {
                XCTAssertEqual(row?.keyLabel, "⇧⌘T")
                XCTAssertEqual(row?.category, "Session")
                XCTAssertNotNil(commands(m, target: nil).items.first { $0.title == "Undo Close" }, "no tab: any computer that can")
            }
        }
        load(s, [("api", [("w1", ["b1"])])], online: false)
        XCTAssertNil(commands(m, target: t).items.first { $0.title == "Undo Close" }, "offline: it could only fail")
    }

    private func settleVisits() async { for _ in 0..<5 { await Task.yield() } }

    // MARK: Open, select, rebuild

    private func open(_ m: AppModel, _ scope: GoToScope = .anything, target: GoToTarget? = nil) throws -> GoToModel {
        m.front.palette.open(scope, target: target)
        let s = try XCTUnwrap(m.front.goTo)
        s.throttle = .milliseconds(30)
        return s
    }

    func testTheEmptyQueryShowsRowsAtOnce() throws {
        let m = model()
        load(server(m), [("api", [("w1", ["b1"]), ("w2", ["b2"])])])
        let s = try open(m)
        XCTAssertFalse(s.rows.isEmpty, "no wait for the index")
        m.front.palette.close()
        XCTAssertNil(m.front.goTo)
    }

    func testATypedQueryFindsTheTab() async throws {
        let m = model()
        let srv = server(m)
        load(srv, [("api", [("w1", ["b1"]), ("logs", ["b2"])])])
        let s = try open(m)
        s.setQuery("logs")
        let found = await eventually { s.rows.first?.id == .tab(srv.id, "api", "logs") }
        XCTAssertTrue(found)
        XCTAssertEqual(s.selected, .tab(srv.id, "api", "logs"))
    }

    func testARebuildBetweenTheArrowAndReturnRunsTheSelectedItem() async throws {
        let m = model()
        let srv = server(m)
        load(srv, [("b", [("w1", ["b1"]), ("w2", ["b2"])])])
        let s = try open(m)
        s.move(by: 1)
        let picked = try XCTUnwrap(s.selected)
        // A new session lands in front: every row below it moves down one.
        load(srv, [("a", [("w9", ["b9"])]), ("b", [("w1", ["b1"]), ("w2", ["b2"])])])
        let rebuilt = await eventually { s.rebuilds > 0 && s.rows.first?.id == .session(srv.id, "a") }
        XCTAssertTrue(rebuilt)
        XCTAssertEqual(s.selected, picked, "the selection stays on its item")
        s.runSelected()
        guard case .tab(_, let sid, let wid) = picked else { return XCTFail("a tab was selected: \(picked)") }
        XCTAssertEqual(m.front.openRequest?.selection, Selection(serverID: srv.id, sessionID: sid, windowID: wid))
        XCTAssertNil(m.front.goTo)
    }

    func testATitleChangeDoesntRebuild() async throws {
        let m = model()
        let srv = server(m)
        load(srv, [("api", [("w1", ["b1"])])])
        let s = try open(m)
        var meta = BlockMeta()
        meta.title = "vim"
        srv.meta["b1"] = meta
        meta.pwd = "/tmp"
        srv.meta["b1"] = meta
        await wait(150)
        XCTAssertEqual(s.rebuilds, 0)
    }

    func testABurstOfAgentChangesRebuildsAtMostOncePerThrottle() async throws {
        let m = model()
        let srv = server(m)
        load(srv, [("api", [("w1", ["b1"]), ("w2", ["b2"])])])
        let s = try open(m)
        s.throttle = .milliseconds(250)
        for i in 0..<6 {
            var meta = BlockMeta()
            meta.statuses = ["claude": ProgramStatus(["id": "claude", "app": "claude", "state": i % 2 == 0 ? "blocked" : "working"])]
            srv.meta[i % 2 == 0 ? "b1" : "b2"] = meta
            await wait(30)
        }
        await wait(300)
        XCTAssertLessThanOrEqual(s.rebuilds, 2)
        XCTAssertGreaterThanOrEqual(s.rebuilds, 1)
    }

    func testAChevronGoesToCommandsAndBackspaceComesBack() throws {
        let m = model()
        load(server(m), [("api", [("w1", ["b1"])])])
        let s = try open(m)
        s.setQuery(">")
        XCTAssertEqual(s.scope, .commands)
        XCTAssertEqual(s.query, "")
        s.backspaceOnEmpty()
        XCTAssertEqual(s.scope, .anything)
        // Without the chevron, backspace leaves the commands palette alone.
        m.front.palette.keyPressed(.commands)
        s.backspaceOnEmpty()
        XCTAssertEqual(s.scope, .commands)
    }

    func testThePaletteKeysSwitchAndClose() throws {
        let m = model()
        load(server(m), [("api", [("w1", ["b1"])])])
        let s = try open(m, .anything)
        s.setQuery("ap")
        m.front.palette.keyPressed(.sessions)
        XCTAssertEqual(s.scope, .sessions)
        XCTAssertEqual(s.query, "ap", "the text stays")
        m.front.palette.keyPressed(.sessions)
        XCTAssertNil(m.front.goTo, "the same key closes it")
    }

    func testTheTentBoardClosesItAndItDoesntOpenUnderIt() throws {
        let m = model()
        load(server(m), [("api", [("w1", ["b1"])])])
        _ = try open(m)
        m.front.boardShown = true
        m.front.palette.boardShown()
        XCTAssertNil(m.front.goTo)
        m.front.palette.open(.anything, target: nil)
        XCTAssertNil(m.front.goTo)
    }

    func testAPlaceThatClosedSaysSoAndLeavesTheRecents() throws {
        let m = model()
        let srv = server(m)
        load(srv, [("api", [("w1", ["b1"]), ("w2", ["b2"])])])
        let id = GoToItemID.tab(srv.id, "api", "w2")
        m.prefs.goToRecents = GoToRecents.record(id, at: Date(), in: [])
        let s = try open(m)
        load(srv, [("api", [("w1", ["b1"])])])
        s.run(id)
        XCTAssertNil(m.front.goTo)
        XCTAssertEqual(Notice.shared.message, "That tab closed.")
        XCTAssertTrue(m.prefs.goToRecents.isEmpty)
        Notice.shared.dismiss()
    }

    func testAPickIsRemembered() throws {
        let m = model()
        let srv = server(m)
        load(srv, [("api", [("w1", ["b1"]), ("w2", ["b2"])])])
        let s = try open(m)
        s.run(.tab(srv.id, "api", "w2"))
        XCTAssertEqual(m.prefs.goToRecents.first?.itemID, .tab(srv.id, "api", "w2"))
    }

    // MARK: The keyboard hold

    func testEveryWayItClosesEndsTheHoldAndAppliesTheLastValue() async throws {
        let m = model()
        load(server(m), [("api", [("w1", ["b1"])])])
        let hold = m.front.palette.padHold
        var applied: [CGFloat] = []
        hold.apply[.pad] = { applied.append($0) }
        let closes: [(String, () -> Void)] = [
            ("Esc", { m.front.goTo?.dismiss() }),
            ("a run", { m.front.palette.run(.command(GoToCommands.appKey("client.settings"))) }),
            ("the tent board", { m.front.palette.boardShown() }),
            ("a palette key", { m.front.palette.keyPressed(.anything) }),
        ]
        for (name, close) in closes {
            applied = []
            _ = try open(m)
            XCTAssertTrue(hold.active, name)
            XCTAssertTrue(hold.offer(.pad, 300), "a new value waits aside while open (\(name))")
            close()
            XCTAssertNil(m.front.goTo, name)
            let ended = await eventually(1) { !hold.active }
            XCTAssertTrue(ended, name)
            XCTAssertEqual(applied, [300], name)
            XCTAssertFalse(hold.offer(.pad, 0), "no hold once closed (\(name))")
        }
    }

    func testAWidthChangeEndsTheHoldAtOnce() throws {
        let m = model()
        let hold = m.front.palette.padHold
        var applied: [CGFloat] = []
        hold.apply[.pad] = { applied.append($0) }
        _ = try open(m)
        _ = hold.offer(.pad, 120)
        hold.endNow()
        XCTAssertFalse(hold.active)
        XCTAssertEqual(applied, [120])
        XCTAssertNotNil(m.front.goTo, "the palette stays; only the hold ends")
        m.front.palette.close()
    }

    func testTheHoldEndsAtTheFirstKeyboardChangeAfterTheHandBack() async throws {
        let m = model()
        let hold = m.front.palette.padHold
        var applied: [CGFloat] = []
        hold.apply[.pad] = { applied.append($0) }
        _ = try open(m)
        _ = hold.offer(.pad, 44)
        m.front.palette.close()
        XCTAssertTrue(hold.active, "it waits for the keyboard")
        _ = hold.offer(.pad, 336)
        let ended = await eventually(0.2) { !hold.active }
        XCTAssertTrue(ended, "well before the 300 ms")
        XCTAssertEqual(applied, [336])
    }

    func testFindsHoldIsDeferredWhileThePaletteIsOpen() throws {
        let m = model()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        m.front.uiWindow = window
        _ = try open(m)
        XCTAssertTrue(FitHoldDeferral.isSet(in: window))
        m.front.palette.close()
        XCTAssertFalse(FitHoldDeferral.isSet(in: window))
    }

    // MARK: Hand-back, with real hosts

    private func hostRig(_ m: AppModel) throws -> (window: UIWindow, panes: WindowPanes, a: TerminalHost, b: TerminalHost,
                                      keyA: TerminalHostPool.Key, keyB: TerminalHostPool.Key) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        try XCTSkipUnless(UIApplication.shared.applicationState == .active, "the test host is not in the foreground")
        let pool = m.pool, panes = WindowPanes()
        func host() -> TerminalHost {
            let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
            let h = TerminalHost(stream: TerminalStream(control: control, sessionID: "s", blockID: "b"), sizing: .mirror,
                                 fontSize: 12, theme: ThemeStore.fallback)
            h.hardwareKeyboard = { false }
            h.frame = CGRect(x: 0, y: 0, width: 10, height: 10)
            window.rootViewController?.view.addSubview(h)
            return h
        }
        let a = host(), b = host()
        let trace = KeyboardTrace()
        for h in [a, b] { trace.follow(h) }
        addTeardownBlock { await trace.stop() }
        self.trace = trace
        let server = UUID()
        let keyA = TerminalHostPool.Key(server: server, session: "s", block: "a")
        let keyB = TerminalHostPool.Key(server: server, session: "s", block: "b")
        pool.add(a, for: keyA)
        pool.add(b, for: keyB)
        panes.take(a, key: keyA)
        panes.take(b, key: keyB)
        return (window, panes, a, b, keyA, keyB)
    }

    private var trace: KeyboardTrace?

    private func settle() async throws {
        for _ in 0..<4 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
        try await trace?.giveBack()
    }

    /// Opens the palette on pane A and puts its field in the window, as the overlay does.
    private func openOnA(_ m: AppModel, _ r: (window: UIWindow, panes: WindowPanes, a: TerminalHost, b: TerminalHost,
                                              keyA: TerminalHostPool.Key, keyB: TerminalHostPool.Key)) -> PaletteField {
        m.front.panes = r.panes
        m.front.palette.open(.anything, target: GoToTarget(serverID: r.keyA.server, sessionID: "s", windowID: "w", blockID: "a"))
        let field = PaletteField(frame: CGRect(x: 0, y: 0, width: 100, height: 30))
        field.focusOnAppear = false
        m.front.goTo?.field = field
        r.window.rootViewController?.view.addSubview(field)
        _ = field.becomeFirstResponder()
        return field
    }

    func testTheKeyboardComesBackAsItWas() async throws {
        for quiet in [false, true] {
            let m = model()
            let r = try hostRig(m)
            r.a.isActive = true
            r.a.retakeKeyboard(quiet ? .quiet : .shown)
            try await settle()
            try XCTSkipUnless(r.a.term.isFirstResponder, "the test host gave no first responder")
            let field = openOnA(m, r)
            XCTAssertTrue(field.isFirstResponder)
            XCTAssertFalse(r.a.term.isFirstResponder)
            m.front.palette.close()
            // In the same turn: the pane takes it from the field directly.
            XCTAssertTrue(r.a.term.isFirstResponder, "quiet \(quiet)")
            XCTAssertEqual(r.a.keyboardQuiet, quiet)
            XCTAssertFalse(field.isFirstResponder)
            try await settle()
            XCTAssertTrue(r.a.term.isFirstResponder, "it keeps it, quiet \(quiet)")
            XCTAssertEqual(r.a.keyboardQuiet, quiet)
            XCTAssertFalse(field.isFirstResponder)
            r.window.isHidden = true
        }
    }

    func testAKeyboardThatWasDownStaysDown() async throws {
        let m = model()
        let r = try hostRig(m)
        r.a.isActive = true
        try await settle()
        if r.a.term.isFirstResponder { _ = r.a.term.resignFirstResponder() }
        let field = openOnA(m, r)
        m.front.palette.close()
        try await settle()
        XCTAssertFalse(r.a.term.isFirstResponder)
        XCTAssertFalse(field.isFirstResponder)
        r.window.isHidden = true
    }

    func testAPickOfAnotherPaneGivesItTheKeyboardOnce() async throws {
        let m = model()
        let r = try hostRig(m)
        r.a.isActive = true
        r.a.retakeKeyboard(.shown)
        try await settle()
        try XCTSkipUnless(r.a.term.isFirstResponder, "the test host gave no first responder")
        _ = openOnA(m, r)
        m.front.palette.close(.other(r.keyB))
        // The new pane becomes the active one, as the tab switch makes it.
        r.a.isActive = false
        r.b.isActive = true
        try await settle()
        XCTAssertTrue(r.b.term.isFirstResponder)
        XCTAssertFalse(r.a.term.isFirstResponder)
        XCTAssertFalse(r.b.keyboardQuiet)
        // Owed once: the next time A becomes active it doesn't take one unasked.
        _ = r.b.term.resignFirstResponder()
        r.b.isActive = false
        r.a.isActive = true
        try await settle()
        XCTAssertFalse(r.a.term.isFirstResponder)
        r.window.isHidden = true
    }

    /// The main thread stalls past the owed keyboard's time after the new pane asked for it: the
    /// pane still gets it.
    func testAStallAfterAPickDoesNotCostThePaneItsKeyboard() async throws {
        let m = model()
        let r = try hostRig(m)
        r.a.isActive = true
        r.a.retakeKeyboard(.shown)
        try await settle()
        try XCTSkipUnless(r.a.term.isFirstResponder, "the test host gave no first responder")
        _ = openOnA(m, r)
        m.front.palette.close(.other(r.keyB))
        r.a.isActive = false
        r.b.isActive = true
        stall(WindowPanes.owedLifetime + 0.1)
        try await settle()
        XCTAssertTrue(r.b.term.isFirstResponder)
        r.window.isHidden = true
    }

    /// The root went with its panes before the picked pane showed, and none comes: the hand-over
    /// runs out all the same, and with it the palette's hold.
    func testAHandOverRunsOutWithoutItsRoot() async throws {
        let m = model()
        var r = try hostRig(m)
        r.a.isActive = true
        r.a.retakeKeyboard(.shown)
        try await settle()
        try XCTSkipUnless(r.a.term.isFirstResponder, "the test host gave no first responder")
        _ = openOnA(m, r)
        m.front.palette.close(.other(r.keyB))
        r.panes = WindowPanes()
        XCTAssertNil(m.front.panes, "the root's panes are gone")
        XCTAssertTrue(m.front.palette.padHold.active, "the hand-over is under way")
        let ended = await eventually(10) { !m.front.palette.padHold.active }
        XCTAssertTrue(ended, "it ran out")
        XCTAssertFalse(r.b.term.isFirstResponder)
        r.window.isHidden = true
    }

    /// UIKit can keep the field after the palette closed: nothing of the palette hangs on it then.
    func testTheFieldLetsGoOfThePaletteAsItCloses() throws {
        final class Thing {}
        let m = model()
        let field = PaletteField(frame: .zero)
        weak var held: Thing?
        do {
            let thing = Thing()
            held = thing
            field.onText = { [thing] _ in _ = thing }
            field.onReturn = { [thing] in _ = thing }
            field.onEscape = { [thing] in _ = thing }
            field.onMove = { [thing] _ in _ = thing }
            field.onBackspaceEmpty = { [thing] in _ = thing }
            field.paletteKey = { [thing] _ in _ = thing; return nil }
            field.onScope = { [thing] _ in _ = thing }
        }
        XCTAssertNotNil(held)
        try open(m).field = field
        m.front.palette.close()
        XCTAssertNil(held)
    }

    private func stall(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    func testAnOwedKeyboardRunsOut() async throws {
        let panes = WindowPanes()
        let key = TerminalHostPool.Key(server: UUID(), session: "s", block: "b")
        var settled = 0
        panes.onOwedSettled = { settled += 1 }
        panes.owe(key, quiet: false)
        XCTAssertNil(panes.takeOwed(TerminalHostPool.Key(server: UUID(), session: "s", block: "x")), "another pane's")
        let expired = await eventually(3) { settled == 1 }
        XCTAssertTrue(expired)
        XCTAssertNil(panes.takeOwed(key))
    }

    // MARK: Keys

    private func keymap(_ list: [(String, String, JSONObject?)]) -> KeymapStore {
        let k = KeymapStore(control: RexControl(address: "", client: ClientInfo(name: "t", version: "0", label: "t")))
        let top = list.reversed().map { KeyBinding(chord: KeyChord(spelling: $0.0)!, action: $0.1, args: $0.2) }
        k.apply(top + KeyDefaults.resolved)
        return k
    }

    func testEachPaletteActionHasItsScope() {
        XCTAssertEqual(command(AppAction.resolve("pane.go_to", nil)), .goTo(.anything))
        XCTAssertEqual(command(AppAction.resolve("session.switch", nil)), .goTo(.sessions))
        XCTAssertEqual(command(AppAction.resolve("client.palette.toggle", nil)), .goTo(.commands))
        XCTAssertEqual(command(AppAction.resolve("client.tab.overview", nil)), .tabOverview)
    }

    private func command(_ a: AppAction?) -> RexCommand? {
        if case .command(let c)? = a { return c }
        return nil
    }

    func testTheUsersInitLuaKeysWin() throws {
        // This user's init.lua: cmd+k clears, shift+cmd+k changes session.
        let k = keymap([("cmd+k", "com.superlogical.terminal.clear", nil), ("shift+cmd+k", "session.switch", nil)])
        guard case .server(let name, _)? = k.resolve([KeyChord(spelling: "cmd+k")!])?.1 else { return XCTFail("cmd+k") }
        XCTAssertEqual(name, "com.superlogical.terminal.clear")
        XCTAssertEqual(command(k.resolve([KeyChord(spelling: "shift+cmd+k")!])?.1), .goTo(.sessions))
        XCTAssertEqual(command(k.resolve([KeyChord(spelling: "cmd+p")!])?.1), .goTo(.anything))
        XCTAssertEqual(command(k.resolve([KeyChord(spelling: "shift+cmd+p")!])?.1), .goTo(.commands))
        XCTAssertEqual(command(k.resolve([KeyChord(spelling: "shift+cmd+\\")!])?.1), .tabOverview)
        XCTAssertEqual(KeyLabel.for(action: "pane.go_to", in: k), "⌘P")
        XCTAssertEqual(KeyLabel.for(action: "session.switch", in: k), "⇧⌘K")
    }

    func testCopyModeAndMuteNeverReachTheServer() {
        for name in ["pane.copy_mode.enter", "pane.copy_mode.search", "client.tab.mute"] {
            XCTAssertNil(AppAction.resolve(name, nil), name)
        }
    }

    func testThePaletteFieldsKeys() {
        let f = PaletteField(frame: .zero)
        XCTAssertEqual(f.keyCommands?.count, 4)
        XCTAssertTrue(f.keyCommands?.allSatisfy { $0.modifierFlags.isEmpty && $0.wantsPriorityOverSystemBehavior } ?? false)
        XCTAssertEqual(f.autocorrectionType, .no)
        XCTAssertEqual(f.autocapitalizationType, .none)
        XCTAssertEqual(f.smartQuotesType, .no)
        XCTAssertEqual(f.smartDashesType, .no)
        XCTAssertEqual(f.spellCheckingType, .no)
        XCTAssertEqual(f.returnKeyType, .go)
        var returned = 0
        f.onReturn = { returned += 1 }
        XCTAssertFalse(f.textFieldShouldReturn(f))
        XCTAssertEqual(returned, 1)
        var backspaced = 0
        f.onBackspaceEmpty = { backspaced += 1 }
        f.deleteBackward()
        XCTAssertEqual(backspaced, 1)
    }

    func testThePaletteFieldsKeysGoQuietWhileComposing() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let f = PaletteField(frame: CGRect(x: 0, y: 0, width: 200, height: 30))
        f.focusOnAppear = false
        window.addSubview(f)
        _ = f.becomeFirstResponder()
        f.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
        try XCTSkipUnless(f.markedTextRange != nil, "no marked text in the test host")
        XCTAssertEqual(f.keyCommands?.count, 0)
        f.unmarkText()
        XCTAssertEqual(f.keyCommands?.count, 4)
    }

    func testTheHoldCmdListShowsThePaletteKeys() {
        let titles = AppShortcuts.list(KeyDefaults.resolved).map(\.title)
        XCTAssertTrue(titles.contains("Go to Anything…"))
        XCTAssertTrue(titles.contains("Change Session…"))
        XCTAssertTrue(titles.contains("Command Palette…"))
        XCTAssertTrue(titles.contains("Show All Tabs"))
    }

    // MARK: Against a server, at every revision

    @MainActor
    final class Rig {
        let fake: FakeRexServer
        let server: ServerConnection
        let model: AppModel

        init(revision: Int?, keymap: FakeRexServer.Reply, lock: AppLock? = nil) async throws {
            fake = try FakeRexServer(revision: revision, serverRevision: revision)
            let address = try await fake.start()
            let name = "GoToRig-\(UUID().uuidString)"
            let d = UserDefaults(suiteName: name)!
            d.removePersistentDomain(forName: name)
            let prefs = Prefs(defaults: d)
            model = AppModel(prefs: prefs, connect: false, lock: lock)
            server = ServerConnection(config: ServerConfig(name: "Desk", url: address), prefs: prefs,
                                      notifier: model.notifier, deviceID: "a1b2c3d4")
            model.servers = [server]
            model.questions.attach(server)
            // Whatever the test host's own screen is like.
            model.front.palette.settles = 0
            model.appActive = { true }
            model.front.palette.sheetUp = { false }
            model.front.palette.fieldHasKeyboard = { false }
            fake.onRequest { r in
                switch r.method {
                case "session.attach", "session.view":
                    return .result(["view": ServerEventsTests.view(r.payload.str("session_id") ?? "")])
                case "session.bootstrap":
                    return .result(ServerEventsTests.bootstrap(["session:1"]))
                case "session.list":
                    return .result(["sessions": [["session_id": "session:1", "label": "zz-1"]]])
                default:
                    return nil
                }
            }
            fake.reply("client.keymap", keymap)
            fake.reply("client.reply", [:])
            fake.reply("hosts.list", ["hosts": [JSONObject]()])
            fake.reply("server.version", ["platform": "darwin_arm64"])
            fake.reply("server.whoami", [:])
            fake.reply("block_creator.list", ServerEventsTests.creators())
        }

        func connect() async {
            server.start()
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, !(server.synced && fake.count("client.keymap") >= 1) {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        func stop() {
            server.stop()
            fake.stop()
        }
    }

    static let configured: JSONObject = [
        "bindings": [["keys": ["cmd+p"], "action": "pane.go_to"] as JSONObject],
        "config": ["hash": "h", "instance_id": "i"] as JSONObject,
        "actions": [["name": "dev_layout", "kind": "lua", "title": "Dev Layout", "category": "Layouts"] as JSONObject],
    ]

    /// A server from before `server_actions`: it lists everything, block methods included.
    static let all: JSONObject = [
        "bindings": [JSONObject](),
        "config": ["hash": "h", "instance_id": "i"] as JSONObject,
        "actions": [["name": "dev_layout", "kind": "lua", "title": "Dev Layout"] as JSONObject,
                    ["name": "com.superlogical.terminal.write", "kind": "block"] as JSONObject,
                    ["name": "com.superlogical.terminal.clear", "kind": "block", "title": "Clear"] as JSONObject],
    ]

    func testLuaRowsAtEveryRevision() async throws {
        for revision in [nil, 13, 16, 18] as [Int?] {
            for reply in [Self.configured, Self.all] {
                let rig = try await Rig(revision: revision, keymap: .result(reply))
                await rig.connect()
                XCTAssertEqual(rig.fake.calls("client.keymap").last?.str("server_actions"), "configured")
                XCTAssertEqual(rig.server.keymap.luaActions.map(\.name), ["dev_layout"], "revision \(String(describing: revision))")
                var c = GoToSource.Copy()
                GoToCommands.add(rig.model.servers, target: nil, waitingCount: 0, into: &c)
                XCTAssertTrue(c.items.contains { $0.title == "Dev Layout" && $0.kind == .command })
                // The palette opens on any of them, and nothing is asked for at open.
                rig.fake.forget()
                rig.model.front.palette.open(.anything, target: nil)
                XCTAssertNotNil(rig.model.front.goTo)
                rig.model.front.palette.close()
                try? await Task.sleep(nanoseconds: 50_000_000)
                XCTAssertEqual(rig.fake.requests.count, 0, "opening asks the server nothing")
                rig.stop()
            }
        }
    }

    func testAKeymapThatFailsGivesNoLuaRows() async throws {
        let rig = try await Rig(revision: 18, keymap: .error(code: "method_not_found", status: 404))
        await rig.connect()
        XCTAssertTrue(rig.server.keymap.luaActions.isEmpty)
        var c = GoToSource.Copy()
        GoToCommands.add(rig.model.servers, target: nil, waitingCount: 0, into: &c)
        XCTAssertFalse(c.items.contains { $0.id == .command("lua:\(rig.server.id.uuidString):dev_layout") })
        XCTAssertTrue(c.items.contains { $0.title == "Settings…" }, "the app's commands still show")
        rig.stop()
    }

    func testARunWithNoPaneSaysPaletteAndFailsLikeAKey() async throws {
        let rig = try await Rig(revision: 18, keymap: .result(Self.configured))
        await rig.connect()
        rig.fake.reply("client.action", .error(code: "method_not_found", status: 404))
        Notice.shared.dismiss()
        rig.model.front.palette.open(.commands, target: nil)
        rig.model.front.goTo?.run(.command("lua:\(rig.server.id.uuidString):dev_layout"))
        let failed = await eventually { Notice.shared.message?.hasPrefix("Couldn't run Dev Layout.") == true }
        XCTAssertTrue(failed)
        let call = rig.fake.calls("client.action").last
        XCTAssertEqual(call?.str("origin"), "palette")
        XCTAssertNil(call?["session_id"])
        Notice.shared.dismiss()
        rig.stop()
    }

    /// A key ran `action` in a pane, and its request has left.
    private func ran(_ rig: Rig, in window: WindowModel? = nil, action: String = "dev_layout", title: String = "Dev Layout") -> ServerRun {
        let run = (window ?? rig.model.front).palette.keyRun(rig.server, block: "block:1a", action: action, title: title)
        run.left()
        return run
    }

    private func prompt(_ id: String, kind: String = "input", action: String? = "dev_layout", extra: JSONObject = [:]) -> JSONObject {
        var q: JSONObject = ["kind": kind, "title": "Branch"]
        for (k, v) in extra { q[k] = v }
        var p: JSONObject = ["call_id": id, "timeout_ms": 120_000, "prompt": q]
        if let action { p["action"] = action }
        return p
    }

    func testAQuestionFromThePhonesOwnRunShowsAndCancelEndsIt() async throws {
        let rig = try await Rig(revision: 18, keymap: .result(Self.configured))
        await rig.connect()
        let run = ran(rig)
        rig.fake.forget()
        rig.fake.send(event: "client_prompt_requested", prompt("call:mine"))
        let shown = await eventually { rig.model.front.goTo?.prompt?.callID == "call:mine" }
        XCTAssertTrue(shown)
        XCTAssertEqual(rig.model.front.goTo?.prompt?.actionTitle, "Dev Layout")
        // Others are declined at once: no action, an unknown kind, and another action's, since a
        // question is on screen already.
        rig.fake.send(event: "client_prompt_requested", prompt("call:noaction", action: nil))
        rig.fake.send(event: "client_prompt_requested", prompt("call:other", action: "other"))
        rig.fake.send(event: "client_prompt_requested", prompt("call:future", kind: "color_wheel"))
        let declined = await eventually { rig.fake.count("client.reply") == 3 }
        XCTAssertTrue(declined)
        XCTAssertEqual(Set(rig.fake.calls("client.reply").compactMap { $0.str("call_id") }), ["call:noaction", "call:other", "call:future"])
        XCTAssertTrue(rig.fake.calls("client.reply").allSatisfy { $0.obj("error")?.str("code") == "not_supported" })
        rig.model.front.goTo?.dismiss()
        let cancelled = await eventually { rig.fake.calls("client.reply").contains { $0.str("call_id") == "call:mine" } }
        XCTAssertTrue(cancelled)
        XCTAssertEqual(rig.fake.calls("client.reply").first { $0.str("call_id") == "call:mine" }?.obj("result")?.bool("cancelled"), true)
        let closed = await eventually { rig.model.front.goTo == nil }
        XCTAssertTrue(closed)
        run.ended(true)
        rig.stop()
    }

    func testAnswersHaveTheirShapesAndABadRequestKeepsItOpen() async throws {
        let rig = try await Rig(revision: 18, keymap: .result(Self.configured))
        await rig.connect()
        _ = ran(rig)
        rig.fake.forget()
        rig.fake.reply("client.reply", .error(code: "bad_request", status: 400))
        rig.fake.send(event: "client_prompt_requested", prompt("call:1", extra: ["value": "mai"]))
        _ = await eventually { rig.model.front.goTo?.prompt != nil }
        let s = try XCTUnwrap(rig.model.front.goTo)
        XCTAssertEqual(s.query, "mai")
        s.setQuery("main")
        s.submit()
        _ = await eventually { rig.fake.count("client.reply") == 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(rig.fake.calls("client.reply").first?.obj("result")?.str("text"), "main")
        XCTAssertNotNil(rig.model.front.goTo?.prompt, "Rex refused the answer: it stays")
        XCTAssertEqual(Notice.shared.message, "Rex didn't accept that answer. Check it and answer again.")
        rig.fake.reply("client.reply", [:])
        s.submit()
        let closed = await eventually { rig.model.front.goTo == nil }
        XCTAssertTrue(closed)
        Notice.shared.dismiss()

        // A pick of several: every checked item, in the items' order.
        rig.fake.forget()
        rig.fake.send(event: "client_prompt_requested", prompt("call:2", kind: "pick", extra: [
            "multiple": true, "items": [["id": "a", "title": "alpha"], ["id": "b", "title": "beta", "selected": true]] as [Any]]))
        _ = await eventually { rig.model.front.goTo?.prompt?.callID == "call:2" }
        let p = try XCTUnwrap(rig.model.front.goTo)
        p.run(.other("item:a"))
        p.confirm()
        _ = await eventually { rig.fake.count("client.reply") == 1 }
        XCTAssertEqual(rig.fake.calls("client.reply").first?.obj("result")?["ids"] as? [String], ["a", "b"])

        // A single pick with typed text of its own.
        _ = await eventually { rig.model.front.goTo == nil }
        rig.fake.forget()
        rig.fake.send(event: "client_prompt_requested", prompt("call:3", kind: "pick", extra: [
            "allow_other": true, "items": [["id": "a", "title": "alpha"]] as [Any]]))
        _ = await eventually { rig.model.front.goTo?.prompt?.callID == "call:3" }
        let o = try XCTUnwrap(rig.model.front.goTo)
        o.setQuery("zeta")
        XCTAssertEqual(o.rows.first?.title, "Use “zeta”")
        o.submit()
        _ = await eventually { rig.fake.count("client.reply") == 1 }
        XCTAssertEqual(rig.fake.calls("client.reply").first?.obj("result")?.str("text"), "zeta")
        rig.stop()
    }

    func testAQuestionEndedElsewhereOrOnAnOldConnectionClosesWithoutAReply() async throws {
        let rig = try await Rig(revision: 18, keymap: .result(Self.configured))
        await rig.connect()
        _ = ran(rig)
        rig.fake.forget()
        rig.fake.send(event: "client_prompt_requested", prompt("call:1"))
        _ = await eventually { rig.model.front.goTo?.prompt != nil }
        rig.fake.send(event: "client_prompt_ended", ["call_id": "call:1", "reason": "answered"])
        let ended = await eventually { rig.model.front.goTo == nil }
        XCTAssertTrue(ended)

        _ = ran(rig)
        rig.fake.send(event: "client_prompt_requested", prompt("call:2"))
        _ = await eventually { rig.model.front.goTo?.prompt?.callID == "call:2" }
        rig.fake.dropAll()
        let gone = await eventually(8) { rig.model.front.goTo == nil }
        XCTAssertTrue(gone, "a new connection closes the old one's question")
        XCTAssertEqual(rig.fake.count("client.reply"), 0)
        rig.stop()
    }

    func testTheReplyDoesntWaitBehindTheRunsAction() async throws {
        let rig = try await Rig(revision: 18, keymap: .result(Self.configured))
        await rig.connect()
        rig.fake.reply("client.action", .none)
        let stream = TerminalStream(control: rig.server.control, sessionID: "session:1", blockID: "block:1a")
        let run = rig.model.front.palette.keyRun(rig.server, block: "block:1a", action: "dev_layout", title: "Dev Layout")
        stream.perform(action: "dev_layout", args: nil, origin: .palette, title: "Dev Layout", left: run.left, ended: run.ended) { _ in }
        _ = await eventually { rig.fake.count("client.action") == 1 }
        rig.fake.send(event: "client_prompt_requested", prompt("call:1"))
        _ = await eventually { rig.model.front.goTo?.prompt != nil }
        rig.model.front.goTo?.setQuery("main")
        rig.model.front.goTo?.submit()
        let replied = await eventually { rig.fake.count("client.reply") == 1 }
        XCTAssertTrue(replied, "the reply left while client.action waited")
        stream.stop()
        rig.stop()
    }

    func testBelowRevision17EveryQuestionIsDeclined() async throws {
        for revision in [nil, 13, 16] as [Int?] {
            let rig = try await Rig(revision: revision, keymap: .result(Self.configured))
            await rig.connect()
            _ = ran(rig)
            rig.fake.forget()
            rig.fake.send(event: "client_prompt_requested", prompt("call:1"))
            let declined = await eventually { rig.fake.count("client.reply") == 1 }
            XCTAssertTrue(declined, "revision \(String(describing: revision))")
            XCTAssertNil(rig.model.front.goTo)
            rig.stop()
        }
    }

    func testUnderTheTentBoardAQuestionIsDeclined() async throws {
        let rig = try await Rig(revision: 18, keymap: .result(Self.configured))
        await rig.connect()
        _ = ran(rig)
        rig.model.front.boardShown = true
        rig.fake.forget()
        rig.fake.send(event: "client_prompt_requested", prompt("call:1"))
        let declined = await eventually { rig.fake.count("client.reply") == 1 }
        XCTAssertTrue(declined)
        XCTAssertEqual(rig.fake.calls("client.reply").first?.obj("error")?.str("code"), "not_supported")
        rig.stop()
    }

    // MARK: Questions of other people's runs

    /// A rig on which a question from elsewhere is held already.
    private func holding(_ id: String = "7", revision: Int = 31, extra: JSONObject = [:]) async throws -> Rig {
        Notice.shared.dismiss()
        let rig = try await Rig(revision: revision, keymap: .result(Self.configured))
        await rig.connect()
        rig.fake.forget()
        rig.fake.send(event: "client_prompt_requested", prompt(id, extra: extra))
        let held = await eventually { rig.model.front.palette.outside.held?.callID == id }
        XCTAssertTrue(held)
        XCTAssertNil(rig.model.front.goTo, "it never opens by itself")
        return rig
    }

    private func replies(_ rig: Rig) -> [JSONObject] { rig.fake.calls("client.reply") }

    func testAQuestionFromElsewhereShowsOneNoticeAndOpensOnlyOnAnswer() async throws {
        let rig = try await holding()
        rig.model.front.palette.settles = 0.4
        XCTAssertNil(Notice.shared.message, "one answered at once on the Mac never shows")
        let noticed = await eventually(5) { Notice.shared.message == "Dev Layout asks: Branch" }
        XCTAssertTrue(noticed)
        XCTAssertEqual(Notice.shared.actionTitle, "Answer")
        Notice.shared.runAction()
        XCTAssertNil(rig.model.front.goTo, "a tap meant for what was under the notice does nothing")
        XCTAssertNotNil(Notice.shared.message)
        await wait(450)
        Notice.shared.runAction()
        let s = try XCTUnwrap(rig.model.front.goTo)
        XCTAssertEqual(s.prompt?.callID, "7")
        s.setQuery("main")
        s.submit()
        s.cancel()
        await wait(100)
        XCTAssertTrue(replies(rig).isEmpty, "nor does a Return or a tap right after the panel came")
        await wait(400)
        s.submit()
        let answered = await eventually { rig.model.front.goTo == nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(replies(rig).map { $0.obj("result")?.str("text") }, ["main"])
        XCTAssertNil(rig.model.front.palette.outside.held)
        rig.stop()
    }

    func testOneAnsweredAtOnceOnTheMacNeverShows() async throws {
        let rig = try await holding()
        rig.fake.send(event: "client_prompt_ended", ["call_id": "7", "reason": "answered"])
        let gone = await eventually { rig.model.front.palette.outside.held == nil }
        XCTAssertTrue(gone)
        await wait(2300)
        XCTAssertNil(Notice.shared.message)
        XCTAssertTrue(replies(rig).isEmpty)
        rig.stop()
    }

    /// Esc, a tap outside and Not Now send nothing: the Mac keeps the question. The palette's
    /// first row brings it back with what was typed.
    func testNotNowSendsNothingAndTheRowBringsItBack() async throws {
        let rig = try await holding()
        rig.model.front.palette.openHeld(try XCTUnwrap(rig.model.front.palette.outside.held).id)
        rig.model.front.goTo?.setQuery("fea")
        rig.model.front.goTo?.dismiss()
        XCTAssertNil(rig.model.front.goTo)
        XCTAssertEqual(rig.model.front.palette.outside.held?.callID, "7")
        for scope in [GoToScope.anything, .commands] {
            rig.model.front.palette.open(scope, target: nil)
            let s = try XCTUnwrap(rig.model.front.goTo)
            XCTAssertEqual(s.rows.first?.title, "Answer “Branch”")
            XCTAssertEqual(s.rows.first?.subtitle, "Dev Layout")
            if s.rows.count > 1 { XCTAssertNotEqual(s.selected, s.rows.first?.id, "Return still runs what it ran") }
            rig.model.front.palette.close()
        }
        rig.model.front.palette.open(.anything, target: nil)
        let s = try XCTUnwrap(rig.model.front.goTo)
        s.run(GoToModel.heldID)
        XCTAssertTrue(rig.model.front.goTo === s, "the palette turns into the question")
        XCTAssertEqual(s.prompt?.callID, "7")
        XCTAssertEqual(s.query, "fea")
        await wait(100)
        XCTAssertTrue(replies(rig).isEmpty)
        s.cancel()
        let cancelled = await eventually { rig.model.front.goTo == nil }
        XCTAssertTrue(cancelled)
        XCTAssertEqual(replies(rig).first?.obj("result")?.bool("cancelled"), true, "Cancel for Everyone ends it")
        rig.stop()
    }

    func testASecondQuestionNeverTakesTheFirstOnesPlace() async throws {
        let rig = try await holding()
        rig.model.front.palette.openHeld(try XCTUnwrap(rig.model.front.palette.outside.held).id)
        rig.fake.send(event: "client_prompt_requested", prompt("8"))
        let declined = await eventually { self.replies(rig).count == 1 }
        XCTAssertTrue(declined)
        XCTAssertEqual(replies(rig).first?.str("call_id"), "8")
        XCTAssertNotNil(replies(rig).first?["error"])
        XCTAssertEqual(rig.model.front.goTo?.prompt?.callID, "7")
        rig.stop()
    }

    func testHowItEndedIsSaidOnlyWhenItWasOpen() async throws {
        for (reason, text) in [("answered", "Answered or cancelled on another device."), ("cancelled", "Dev Layout stopped asking.")] {
            let rig = try await holding()
            rig.model.front.palette.openHeld(try XCTUnwrap(rig.model.front.palette.outside.held).id)
            rig.fake.send(event: "client_prompt_ended", ["call_id": "7", "reason": reason])
            let closed = await eventually { rig.model.front.goTo == nil }
            XCTAssertTrue(closed)
            XCTAssertEqual(Notice.shared.message, text)
            XCTAssertTrue(replies(rig).isEmpty)
            rig.stop()
        }
        Notice.shared.dismiss()
    }

    /// Rex ends a question with its connection and never asks again.
    func testADropClosesItAndItDoesNotComeBack() async throws {
        let rig = try await holding()
        rig.model.front.palette.openHeld(try XCTUnwrap(rig.model.front.palette.outside.held).id)
        let serial = rig.server.connectionSerial
        rig.fake.dropAll()
        let closed = await eventually(8) { rig.model.front.goTo == nil }
        XCTAssertTrue(closed)
        XCTAssertEqual(Notice.shared.message, OutsideQuestion.connectionDropped)
        XCTAssertNil(rig.model.front.palette.outside.held)
        let back = await eventually(15) { rig.server.connectionSerial > serial && rig.server.synced }
        XCTAssertTrue(back)
        await wait(200)
        XCTAssertNil(rig.model.front.goTo)
        XCTAssertTrue(replies(rig).isEmpty)
        Notice.shared.dismiss()
        rig.stop()
    }

    /// Rex answers `busy` when the two leave in one moment: the action waits for the decline's answer.
    func testThePhonesOwnRunWaitsUntilTheHeldQuestionIsLetGo() async throws {
        let rig = try await holding()
        rig.fake.delay("client.reply", seconds: 0.3)
        let stream = TerminalStream(control: rig.server.control, sessionID: "session:1", blockID: "block:1a")
        let center = rig.model.front.palette, server = rig.server
        stream.perform(action: "dev_layout", args: nil, first: { await center.clearTheWay(server) }) { _ in }
        let declined = await eventually { self.replies(rig).count == 1 }
        XCTAssertTrue(declined)
        XCTAssertNotNil(replies(rig).first?["error"], "declined, not cancelled")
        await wait(100)
        XCTAssertEqual(rig.fake.count("client.action"), 0)
        let ran = await eventually { rig.fake.count("client.action") == 1 }
        XCTAssertTrue(ran)
        stream.stop()
        rig.stop()
    }

    func testARunWithNoPaneLetsGoOfItToo() async throws {
        let rig = try await holding()
        _ = await rig.model.front.palette.runAlone("dev_layout", title: "Dev Layout", on: rig.server, showing: true)
        XCTAssertEqual(rig.fake.requests.map(\.method), ["client.reply", "client.action"])
        rig.stop()
    }

    /// The phone's own question, while the person types on: it waits behind its notice.
    func testAnOwnQuestionNeverTakesTheKeyboardFromTyping() async throws {
        for typing in ["field", "sheet", "pane", "palette"] {
            Notice.shared.dismiss()
            let rig = try await Rig(revision: 31, keymap: .result(Self.configured))
            await rig.connect()
            let stream = TerminalStream(control: rig.server.control, sessionID: "session:1", blockID: "block:1a")
            _ = ran(rig)
            await wait(50)
            rig.fake.forget()
            switch typing {
            case "field": rig.model.front.palette.fieldHasKeyboard = { true }
            case "sheet": rig.model.front.palette.sheetUp = { true }
            case "pane": stream.send(text: "l")
            default: rig.model.front.palette.open(.anything, target: nil)
            }
            let open = rig.model.front.goTo
            rig.fake.send(event: "client_prompt_requested", prompt("9"))
            let held = await eventually { rig.model.front.palette.outside.held?.callID == "9" }
            XCTAssertTrue(held, typing)
            XCTAssertTrue(rig.model.front.goTo === open && open?.prompt == nil, typing)
            if typing == "field" || typing == "pane" {
                let noticed = await eventually { Notice.shared.actionTitle == "Answer" }
                XCTAssertTrue(noticed, typing)
                Notice.shared.runAction()
                XCTAssertEqual(rig.model.front.goTo?.prompt?.callID, "9")
                rig.model.front.goTo?.dismiss()
                let cancelled = await eventually { self.replies(rig).first?.obj("result")?.bool("cancelled") == true }
                XCTAssertTrue(cancelled, "Esc still cancels the phone's own")
            } else {
                await wait(200)
                XCTAssertNil(Notice.shared.message, "\(typing): it waits until nothing is over the screen")
            }
            stream.stop()
            rig.stop()
        }
        Notice.shared.dismiss()
    }

    func testAPanesQuestionIsAnsweredHereOrDeclinedAtOnce() async throws {
        let rename = "com.superlogical.fs.rename"
        for busy in [false, true] {
            let rig = try await Rig(revision: 69, keymap: .result(Self.configured))
            await rig.connect()
            _ = ran(rig, action: rename, title: "Rename")
            rig.model.front.palette.fieldHasKeyboard = { busy }
            rig.fake.forget()
            rig.fake.send(event: "client_prompt_requested", prompt("5", action: rename))
            if busy {
                let declined = await eventually { self.replies(rig).first?["error"] != nil }
                XCTAssertTrue(declined)
                XCTAssertNil(rig.model.front.palette.outside.held)
                XCTAssertNil(rig.model.front.goTo)
            } else {
                let shown = await eventually { rig.model.front.goTo?.prompt?.actionTitle == "Rename" }
                XCTAssertTrue(shown)
                // Nobody here ran this one.
                rig.fake.send(event: "client_prompt_requested", prompt("6", action: "com.superlogical.fs.filter"))
                let declined = await eventually { self.replies(rig).first?.str("call_id") == "6" }
                XCTAssertTrue(declined)
            }
            rig.stop()
        }
    }

    /// Asked for here but not gone out yet: a question of that action is someone else's.
    func testAQuestionThatCameBeforeTheRunLeftIsNotItsOwn() async throws {
        let rig = try await Rig(revision: 31, keymap: .result(Self.configured))
        await rig.connect()
        let run = rig.model.front.palette.keyRun(rig.server, block: "block:1a", action: "dev_layout", title: "Dev Layout")
        rig.fake.send(event: "client_prompt_requested", prompt("1"))
        let held = await eventually { rig.model.front.palette.outside.held?.callID == "1" }
        XCTAssertTrue(held)
        XCTAssertEqual(rig.model.front.palette.outside.held?.isElsewhere, true)
        XCTAssertNil(rig.model.front.goTo)
        run.ended(false)
        rig.stop()
    }

    func testAnActionMeantForAnotherConnectionIsNotSent() async throws {
        let rig = try await Rig(revision: 31, keymap: .result(Self.configured))
        await rig.connect()
        rig.fake.reply("client.action", [:])
        let serial = rig.server.connectionSerial
        do {
            _ = try await rig.server.runAction(name: "dev_layout", args: nil, on: serial - 1)
            XCTFail("it was sent")
        } catch let e as RexError { XCTAssertTrue(e.neverSent) }
        XCTAssertEqual(rig.fake.count("client.action"), 0)
        _ = try await rig.server.runAction(name: "dev_layout", args: nil, on: serial)
        XCTAssertEqual(rig.fake.count("client.action"), 1)
        rig.stop()
    }

    /// On a later connection its `call_id` is another question's.
    func testAnAnswerNeverGoesToAnotherConnection() async throws {
        Notice.shared.dismiss()
        let rig = try await Rig(revision: 31, keymap: .result(Self.configured))
        await rig.connect()
        rig.fake.forget()
        let old = try XCTUnwrap(PromptRequest(prompt("1"), connectionSerial: rig.server.connectionSerial - 1))
        rig.model.front.palette.open(.anything, target: nil)
        let s = try XCTUnwrap(rig.model.front.goTo)
        s.showPrompt(try XCTUnwrap(PalettePrompt(old, serverID: rig.server.id, source: .ownRun(1), actionTitle: "Dev Layout")))
        s.submit()
        let said = await eventually { Notice.shared.message == "Didn't send your answer: the connection dropped." }
        XCTAssertTrue(said)
        await wait(100)
        XCTAssertTrue(replies(rig).isEmpty)
        Notice.shared.dismiss()
        rig.stop()
    }

    /// Neither a change on the computer nor a search still running puts the list back over a question.
    func testAnOpenQuestionKeepsItsRows() async throws {
        let m = model()
        let a = server(m)
        load(a, [("api", [("w1", ["b1"])])])
        let r = try XCTUnwrap(PromptRequest(prompt("1", kind: "pick", extra: ["items": [["id": "x", "title": "main"]] as [Any]])))
        let question = try XCTUnwrap(PalettePrompt(r, serverID: a.id, source: .ownRun(1), actionTitle: "Dev Layout"))
        for change in ["search", "server"] {
            m.front.palette.open(.anything, target: nil)
            let s = try XCTUnwrap(m.front.goTo)
            s.throttle = .milliseconds(1)
            if change == "search" { s.setQuery("api") }
            s.showPrompt(question)
            if change == "server" { load(a, [("api", [("w1", ["b1"]), ("w2", ["b2"])])]) }
            await wait(300)
            XCTAssertEqual(s.rows.map(\.id), [.other("item:x")], change)
            XCTAssertEqual(s.selected, .other("item:x"), change)
            m.front.palette.close()
        }
    }

    // MARK: Two windows

    private func second(_ rig: Rig) -> WindowModel {
        let w = WindowModel(app: rig.model)
        w.palette.settles = 0
        w.palette.sheetUp = { false }
        w.palette.fieldHasKeyboard = { false }
        return w
    }

    func testAQuestionGoesToTheWindowThatRanItsAction() async throws {
        let rig = try await Rig(revision: 31, keymap: .result(Self.configured))
        await rig.connect()
        let front = rig.model.front, other = second(rig)
        let run = ran(rig, in: other)
        rig.fake.forget()
        rig.fake.send(event: "client_prompt_requested", prompt("1"))
        let shown = await eventually { other.goTo?.prompt?.callID == "1" }
        XCTAssertTrue(shown)
        XCTAssertTrue(front.goTo == nil && front.palette.outside.held == nil)
        XCTAssertTrue(replies(rig).isEmpty)
        // Its end reaches the window that shows it.
        rig.fake.send(event: "client_prompt_ended", ["call_id": "1", "reason": "answered"])
        let closed = await eventually { other.goTo == nil }
        XCTAssertTrue(closed)
        // Both ran it: the one that ran it last.
        let later = ran(rig, in: front)
        rig.fake.send(event: "client_prompt_requested", prompt("2"))
        let here = await eventually { front.goTo?.prompt?.callID == "2" }
        XCTAssertTrue(here)
        XCTAssertNil(other.goTo)
        run.ended(true)
        later.ended(true)
        rig.stop()
    }

    func testAQuestionNobodyHereRanGoesToTheWindowUsedLastWithItsNotice() async throws {
        Notice.shared.dismiss()
        let rig = try await Rig(revision: 31, keymap: .result(Self.configured))
        await rig.connect()
        let front = rig.model.front, other = second(rig)
        XCTAssertNil(other.palette.outside.held)
        rig.fake.send(event: "client_prompt_requested", prompt("1"))
        let noticed = await eventually(5) { Notice.shared.actionTitle == "Answer" }
        XCTAssertTrue(noticed)
        XCTAssertEqual(front.palette.outside.held?.callID, "1")
        XCTAssertNil(other.palette.outside.held)
        XCTAssertTrue(Notice.shared.draws(in: nil, of: front))
        XCTAssertFalse(Notice.shared.draws(in: nil, of: other))
        Notice.shared.dismiss()
        rig.stop()
    }

    /// Rex finds the app busy whichever window holds the question.
    func testARunInOneWindowLetsGoOfTheQuestionAnotherHolds() async throws {
        let rig = try await Rig(revision: 31, keymap: .result(Self.configured))
        await rig.connect()
        let other = second(rig)
        other.palette.fieldHasKeyboard = { true }
        _ = ran(rig, in: other)
        rig.fake.forget()
        rig.fake.send(event: "client_prompt_requested", prompt("1"))
        let held = await eventually { other.palette.outside.held?.callID == "1" }
        XCTAssertTrue(held)
        _ = await rig.model.front.palette.runAlone("dev_layout", title: "Dev Layout", on: rig.server, showing: true)
        XCTAssertEqual(rig.fake.requests.map(\.method), ["client.reply", "client.action"])
        XCTAssertNil(other.palette.outside.held)
        Notice.shared.dismiss()
        rig.stop()
    }

    func testBehindOtherAppsItIsLetGoAndAShortTripKeepsIt() async throws {
        for long in [false, true] {
            let rig = try await holding()
            rig.model.front.palette.openHeld(try XCTUnwrap(rig.model.front.palette.outside.held).id)
            rig.model.front.palette.awayTime = long ? .milliseconds(50) : .seconds(15)
            rig.model.questions.enteredBackground()
            rig.fake.send(event: "client_prompt_requested", prompt("8"))
            let declined = await eventually { self.replies(rig).contains { $0.str("call_id") == "8" } }
            XCTAssertTrue(declined, "none is taken there")
            if long {
                let gone = await eventually { self.replies(rig).contains { $0.str("call_id") == "7" && $0["error"] != nil } }
                XCTAssertTrue(gone)
                XCTAssertNil(rig.model.front.goTo)
            }
            rig.model.questions.becameActive()
            await wait(100)
            XCTAssertEqual(rig.model.front.goTo?.prompt?.callID, long ? nil : "7")
            XCTAssertEqual(replies(rig).count, long ? 2 : 1, "one word for each")
            rig.stop()
        }
    }

    func testNotInFrontOrUnderTheBoardItIsDeclinedAndTheBoardLetsGoOfAHeldOne() async throws {
        let rig = try await holding()
        rig.model.front.boardShown = true
        rig.model.front.palette.boardShown()
        let first = await eventually { self.replies(rig).count == 1 }
        XCTAssertTrue(first)
        rig.fake.send(event: "client_prompt_requested", prompt("8"))
        let second = await eventually { self.replies(rig).count == 2 }
        XCTAssertTrue(second)
        rig.model.front.boardShown = false
        rig.model.appActive = { false }
        rig.fake.send(event: "client_prompt_requested", prompt("9"))
        let third = await eventually { self.replies(rig).count == 3 }
        XCTAssertTrue(third)
        XCTAssertTrue(replies(rig).allSatisfy { $0.obj("error")?.str("code") == "not_supported" })
        rig.stop()
    }

    func testALateAnswerSaysSo() async throws {
        let rig = try await holding()
        rig.model.front.palette.openHeld(try XCTUnwrap(rig.model.front.palette.outside.held).id)
        rig.fake.reply("client.reply", .error(code: "not_found", status: 404))
        rig.model.front.goTo?.submit()
        let closed = await eventually { rig.model.front.goTo == nil && Notice.shared.message == OutsideQuestion.over }
        XCTAssertTrue(closed)
        Notice.shared.dismiss()
        rig.stop()
    }
}
