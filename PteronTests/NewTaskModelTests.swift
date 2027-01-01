import Foundation
import RexKit
import XCTest
@testable import Pteron

/// New Task against a Rex server in this process: one request per start, nothing typed, the
/// message in one safe place whatever happens, and the computer and folder the person saw.
@MainActor
final class NewTaskModelTests: XCTestCase {
    private typealias Rig = PanesServerTests.Rig
    private typealias Store = PanesServerTests.Store
    private nonisolated static let terminal = PanesServerTests.terminal

    /// What the fake computer does with a new tab. Its views follow it: only a tab that was made
    /// is in one.
    private enum Outcome {
        case made
        case refused(String)
        /// The request arrives and is never answered.
        case unanswered
        /// Its program ended at once and took the tab along.
        case endedAtOnce
    }

    /// The fake computer's folders, programs and answers. Asked on its queue.
    private final class World: @unchecked Sendable {
        // `@unchecked`: everything is only touched under `lock`.
        private let lock = NSLock()
        private let store: Store
        private var outcome = Outcome.made
        /// Each pane's folder; the others work in `/work/app`.
        private var folders: [String: String] = [:]
        private var programs = ["/opt/homebrew/bin": ["claude"]]
        /// The status of a folder that is none of the program folders.
        private var status = "ok"
        /// Panes whose folder listing is refused, as one that closed refuses it.
        private var refusing: Set<String> = []
        /// Methods, or `list_dir <path>`, that get no answer.
        private var silent: Set<String> = []

        init(_ store: Store) { self.store = store }

        func set(outcome: Outcome? = nil, folders: [String: String]? = nil, programs: [String: [String]]? = nil,
                 status: String? = nil, refusing: Set<String>? = nil, silent: Set<String>? = nil) {
            lock.withLock {
                self.outcome = outcome ?? self.outcome
                self.folders = folders ?? self.folders
                self.programs = programs ?? self.programs
                self.status = status ?? self.status
                self.refusing = refusing ?? self.refusing
                self.silent = silent ?? self.silent
            }
        }

        func answer(_ r: FakeRexServer.Request) -> FakeRexServer.Reply? {
            lock.withLock {
                if silent.contains(r.method) { return FakeRexServer.Reply.none }
                let block = r.payload.str("block_id") ?? ""
                switch r.method {
                case "session.new_window": return makeTab(r)
                case "\(NewTaskModelTests.terminal).process":
                    return .result(["foreground": ["name": "zsh", "cwd": folders[block] ?? "/work/app"] as JSONObject])
                case "\(NewTaskModelTests.terminal).list_dir":
                    let path = r.payload.obj("args")?.str("path") ?? ""
                    if silent.contains("list_dir \(path)") { return FakeRexServer.Reply.none }
                    if refusing.contains(block) { return .error(code: "block_not_found", status: 404) }
                    let known = AgentLook.folders.contains(path)
                    // A folder and a longer name beside the programs: neither is one.
                    var entries: [JSONObject] = [["name": "codex", "file": false], ["name": "opencode-old", "file": true]]
                    for program in programs[path] ?? [] { entries.append(["name": program, "file": true]) }
                    return .result(["path": path, "home": "/Users/sam", "status": known ? "ok" : status, "entries": entries])
                default: return nil
                }
            }
        }

        private func makeTab(_ r: FakeRexServer.Request) -> FakeRexServer.Reply {
            let made = FakeRexServer.Reply.result(["window_id": "window:9", "block_ids": ["p"]])
            switch outcome {
            case .refused(let code): return .error(code: code, status: 409)
            case .unanswered: return FakeRexServer.Reply.none
            case .endedAtOnce: return made
            case .made:
                let sid = r.payload.str("session_id") ?? ""
                var view = store.view(sid)
                view["revision"] = (view.int("revision") ?? 0) + 1
                view["windows"] = view.arr("windows") + [Store.window("window:9", focused: "p", single: "p")]
                store.setView(sid, view)
                return made
            }
        }
    }

    private var rig: Rig!
    private var other: Rig?
    private var world: World!

    /// The creator list of a server that starts tasks.
    private nonisolated static func creators(_ options: [String] = ["cwd", "command", "interactive"], lists: Bool = true) -> JSONObject {
        let known = Dictionary(uniqueKeysWithValues: options.map { ($0, [:] as JSONObject) })
        let methods: JSONObject = lists ? ["list_dir": [:] as JSONObject] : ["process": [:] as JSONObject]
        return ["creators": [["name": terminal, "host_id": "host-a", "api": ["methods": methods] as JSONObject,
                              "flavors": [["flavor": "\(terminal).shell", "options_schema": ["properties": known] as JSONObject] as JSONObject],
        ] as JSONObject]]
    }

    private func connect(platform: String = "darwin_arm64", creators: JSONObject = NewTaskModelTests.creators()) async throws {
        rig = try await Rig()
        let world = World(rig.store)
        self.world = world
        rig.hooks.set { world.answer($0) }
        rig.fake.reply("block_creator.list", creators)
        rig.fake.reply("server.version", ["platform": platform])
        rig.fake.reply("session.focus_window", [:])
        await rig.connect()
        _ = await eventually { self.rig.server.platform != nil }
        rig.model.servers = [rig.server]
        rig.model.front.selection = Selection(serverID: rig.server.id, sessionID: "session:1", windowID: "window:1")
        rig.fake.forget()
    }

    override func tearDown() async throws {
        rig?.stop()
        other?.stop()
        rig = nil
        other = nil
        world = nil
    }

    private func sheet(_ message: String = "Fix the tests") async throws -> NewTaskModel {
        rig.model.front.showNewTask()
        let task = try XCTUnwrap(rig.model.front.newTask)
        task.message = message
        let ready = await eventually { task.canStart && !task.findingAgents }
        XCTAssertTrue(ready)
        return task
    }

    private func draft(_ session: String = "session:1", _ block: String = "p") -> String {
        rig.model.compose.slots.slot(for: .init(server: rig.server.id, session: session, block: block)).text
    }

    private func options(_ call: JSONObject?) -> JSONObject? { call?.obj("layout")?.obj("block")?.obj("options") }
    private func command() -> [String]? { options(rig.fake.calls("session.new_window").first)?["command"] as? [String] }
    private var starts: Int { rig.fake.count("session.new_window") + rig.fake.count("session.create") }

    private func status(_ state: String) {
        rig.fake.send(session: "session:1", event: "block_event", [
            "block_id": "p", "name": "program_status_changed",
            "payload": ["id": "claude", "record": ["app": "claude", "state": state] as JSONObject] as JSONObject,
        ])
    }

    /// Removes a tab, as another client closes it.
    private func closeTab(_ id: String, in sid: String = "session:1") {
        var view = rig.store.view(sid)
        view["revision"] = (view.int("revision") ?? 0) + 1
        view["windows"] = view.arr("windows").filter { $0.str("window_id") != id }
        rig.store.setView(sid, view)
        rig.server.refreshView(sid)
    }

    // MARK: The start

    func testStartMakesOneTabWithTheMessageAndTypesNothing() async throws {
        try await connect()
        let task = try await sheet()
        XCTAssertEqual(task.folder, .path("/work/app"))
        XCTAssertEqual(task.agent, .claude)
        XCTAssertNil(task.note)
        task.start()
        task.start()
        await task.run?.value

        XCTAssertNil(rig.model.front.newTask, "the sheet closed")
        XCTAssertEqual(starts, 1, "two taps, one tab")
        let call = rig.fake.calls("session.new_window").first
        XCTAssertEqual(command(), ["claude", "Fix the tests"])
        XCTAssertEqual(options(call)?.str("cwd"), "/work/app")
        XCTAssertEqual(options(call)?.bool("interactive"), true)
        XCTAssertEqual(call?.bool("focus"), false, "only showing it makes it the active tab")
        XCTAssertEqual(rig.fake.count("\(Self.terminal).write"), 0)
        XCTAssertEqual(draft(), "Fix the tests", "until the agent has it")
        XCTAssertEqual(rig.model.front.openRequest?.selection.windowID, "window:9")

        status("working")
        let cleared = await eventually { self.draft().isEmpty }
        XCTAssertTrue(cleared)
        XCTAssertEqual(rig.server.taskFolders, ["/work/app"])
    }

    /// The tab on screen closes while the request is out: the sheet still ends, on the new tab.
    func testATabThatClosesUnderTheSheetDoesntHoldIt() async throws {
        try await connect()
        let task = try await sheet()
        rig.fake.delay("session.new_window", seconds: 0.6)
        task.start()
        let left = await eventually { self.starts == 1 }
        XCTAssertTrue(left)
        closeTab("window:1")
        let moved = await eventually { self.rig.model.front.selection?.windowID != "window:1" }
        XCTAssertTrue(moved)
        await task.run?.value
        XCTAssertNil(rig.model.front.newTask)
        XCTAssertEqual(rig.model.front.openRequest?.selection.windowID, "window:9")
    }

    /// Something else came on screen meanwhile: the sheet ends, and nothing pulls the person away.
    func testSomeoneWhoIsElsewhereStaysThere() async throws {
        try await connect()
        let task = try await sheet()
        // Before the request, while the folder is checked: the tab on screen is that of the tap.
        rig.fake.delay("\(Self.terminal).list_dir", seconds: 0.3)
        task.start()
        rig.model.front.selection = Selection(serverID: rig.server.id, sessionID: "session:1", windowID: "window:2")
        await task.run?.value
        XCTAssertNil(rig.model.front.newTask)
        XCTAssertNil(rig.model.front.openRequest)
        XCTAssertEqual(rig.fake.calls("session.new_window").first?.bool("focus"), false)
    }

    /// The tab was made, and the connection drops before it can be read: the sheet waits for it,
    /// and asks for no second one.
    func testATabMadeBeforeADropOpensAfterTheReconnect() async throws {
        try await connect()
        let task = try await sheet()
        world.set(silent: ["session.view"])
        task.start()
        let made = await eventually { task.step == .made(late: false) && self.rig.fake.count("session.view") > 0 }
        XCTAssertTrue(made)
        XCTAssertTrue(rig.model.front.newTask === task)
        world.set(silent: [])
        rig.fake.dropAll()
        await task.run?.value
        XCTAssertEqual(task.step, .made(late: true))
        XCTAssertEqual(task.note, "Created on Desk, not shown yet. It opens by itself when Desk answers.")
        XCTAssertFalse(task.canStart)
        XCTAssertEqual(draft(), "Fix the tests")

        let shown = await eventually { self.rig.model.front.openRequest?.selection.windowID == "window:9" }
        XCTAssertTrue(shown)
        XCTAssertNil(rig.model.front.newTask)
        XCTAssertEqual(starts, 1)
    }

    /// A new session whose attach fails has a tab nobody can use yet.
    func testANewSessionWaitsForItsAttach() async throws {
        try await connect()
        rig.fake.reply("session.create", ["session_id": "session:7", "initial_windows": [
            ["window_id": "window:7", "block_ids": ["q"]] as JSONObject,
        ]])
        rig.store.setView("session:7", Store.view("session:7", revision: 1, windows: [Store.window("window:7", focused: "q", single: "q")]))
        let made = try await rig.server.startTask(session: nil, folder: nil, command: ["claude"])
        XCTAssertEqual(made, .init(session: "session:7", window: "window:7", block: "q"))
        let window = rig.fake.calls("session.create").first?.arr("initial_windows").first
        XCTAssertEqual(options(window)?["command"] as? [String], ["claude"])
        XCTAssertNil(options(window)?["cwd"])

        let world = try XCTUnwrap(world)
        rig.hooks.set { $0.method == "session.attach" ? .error(code: "internal", status: 500) : world.answer($0) }
        let early = await rig.server.finds(made)
        XCTAssertNil(early, "it is there, and can't be shown")
        rig.hooks.set { world.answer($0) }
        let found = await rig.server.finds(made)
        XCTAssertEqual(found, true)
        XCTAssertNotNil(rig.server.views["session:7"]?.window("window:7"))
    }

    /// The program ended and took its tab along before the app saw either.
    func testATabThatIsGoneBeforeItShowsLeavesTheMessageInTheSheet() async throws {
        try await connect()
        world.set(outcome: .endedAtOnce)
        let task = try await sheet()
        task.start()
        await task.run?.value
        XCTAssertTrue(rig.model.front.newTask === task)
        XCTAssertEqual(task.message, "Fix the tests")
        XCTAssertTrue(task.problem?.contains("ended right after it started") == true, task.problem ?? "nothing said")
        XCTAssertTrue(task.canStart)
        XCTAssertTrue(draft().isEmpty, "one copy")
        XCTAssertNil(rig.model.front.openRequest)
    }

    /// The same with the sheet closed meanwhile: the next one has the message.
    func testATabThatIsGoneAfterTheSheetWentBringsTheMessageBack() async throws {
        try await connect()
        world.set(outcome: .endedAtOnce)
        let task = try await sheet()
        rig.fake.delay("session.new_window", seconds: 0.3)
        task.start()
        let left = await eventually { self.starts == 1 }
        XCTAssertTrue(left)
        rig.model.front.closeNewTask(discarding: true)
        await task.run?.value
        rig.model.front.showNewTask()
        XCTAssertEqual(rig.model.front.newTask?.message, "Fix the tests")
    }

    /// The program failed and its tab stays open, as Rex leaves it, to show why.
    func testALaunchThatFailsAtOnceBringsTheMessageBack() async throws {
        try await connect()
        let task = try await sheet()
        rig.fake.delay("session.new_window", seconds: 0.3)
        task.start()
        let left = await eventually { self.starts == 1 }
        XCTAssertTrue(left)
        rig.fake.send(session: "session:1", event: "block_event",
                      ["block_id": "p", "name": "child_exited", "payload": ["exit_code": 127] as JSONObject])
        await task.run?.value
        XCTAssertEqual(rig.model.front.openRequest?.selection.windowID, "window:9")
        XCTAssertTrue(draft().isEmpty)
        rig.model.front.showNewTask()
        XCTAssertEqual(rig.model.front.newTask?.message, "Fix the tests")
    }

    func testAnUnknownFateIsNeverSentAgainByItself() async throws {
        try await connect()
        world.set(outcome: .unanswered)
        let task = try await sheet()
        task.start()
        let left = await eventually { self.starts == 1 }
        XCTAssertTrue(left)
        rig.fake.dropAll()
        await task.run?.value
        XCTAssertEqual(task.problem, "The connection dropped. Check the tabs before trying again.")
        XCTAssertEqual(task.message, "Fix the tests")
        XCTAssertTrue(rig.model.front.newTask === task, "the sheet stays")
        let back = await eventually { self.rig.server.connectionSerial == 2 && self.rig.server.synced }
        XCTAssertTrue(back)
        XCTAssertEqual(starts, 1)
    }

    func testASlowAnswerSaysSoAndCancelNeverLosesTheMessage() async throws {
        try await connect()
        let task = try await sheet()
        task.slowAfter = .milliseconds(100)
        rig.fake.delay("session.new_window", seconds: 0.8)
        task.start()
        let said = await eventually { task.problem?.contains("hasn't answered yet") == true }
        XCTAssertTrue(said)
        XCTAssertFalse(task.canStart)
        rig.model.front.closeNewTask(discarding: true)
        await task.run?.value
        XCTAssertEqual(draft(), "Fix the tests")
        XCTAssertEqual(rig.fake.calls("session.new_window").first?.bool("focus"), false)
        XCTAssertEqual(rig.fake.count("session.focus_window"), 0, "nothing moves anyone after Cancel")
        XCTAssertNil(rig.model.front.openRequest)
    }

    /// Closed while the folder is checked: nothing starts behind the person's back.
    func testAStartEndsWithItsSheet() async throws {
        try await connect()
        let task = try await sheet()
        rig.fake.delay("\(Self.terminal).list_dir", seconds: 0.3)
        task.start()
        rig.model.front.closeNewTask()
        await task.run?.value
        XCTAssertEqual(starts, 0)
        rig.model.front.showNewTask()
        XCTAssertEqual(rig.model.front.newTask?.message, "Fix the tests")
    }

    /// The sheet went while the request was out, and the request failed: the next sheet has it.
    func testAFailureAfterTheSheetWentBringsTheMessageBack() async throws {
        try await connect()
        world.set(outcome: .refused("conflict"))
        let task = try await sheet()
        rig.fake.delay("session.new_window", seconds: 0.3)
        task.start()
        let left = await eventually { self.starts == 1 }
        XCTAssertTrue(left)
        rig.model.front.closeNewTask()
        await task.run?.value
        rig.model.front.showNewTask()
        XCTAssertEqual(rig.model.front.newTask?.message, "Fix the tests")
    }

    /// A push tapped with the sheet up closes it: what was written is there next time. Cancel drops it.
    func testOnlyCancelDropsTheMessage() async throws {
        try await connect()
        _ = try await sheet("Half a thought")
        rig.model.front.closeNewTask()
        rig.model.front.showNewTask()
        XCTAssertEqual(rig.model.front.newTask?.message, "Half a thought")
        rig.model.front.closeNewTask(discarding: true)
        rig.model.front.showNewTask()
        XCTAssertEqual(rig.model.front.newTask?.message, "")
    }

    // MARK: The computer

    /// The tab on screen is on a computer that can't start tasks: the one that can isn't taken
    /// by itself.
    func testAnotherComputerIsChosenByThePerson() async throws {
        try await connect()
        let old = try await Rig()
        other = old
        await old.connect()
        rig.model.servers = [old.server, rig.server]
        rig.model.front.selection = Selection(serverID: old.server.id, sessionID: "session:1", windowID: "window:1")
        rig.model.front.showNewTask()
        let task = try XCTUnwrap(rig.model.front.newTask)
        task.message = "Fix the tests"
        XCTAssertNil(task.server)
        XCTAssertEqual(task.note, "Desk can't start a task now. Choose the computer to start it on.")
        XCTAssertFalse(task.canStart)
        task.start()
        XCTAssertNil(task.run)

        task.choose(rig.server)
        XCTAssertEqual(task.folder, .home, "nothing of the other computer's")
        let ready = await eventually { task.canStart }
        XCTAssertTrue(ready)
        XCTAssertEqual(task.message, "Fix the tests")
    }

    func testAnOlderRexIsNotOfferedIt() async throws {
        for options in [[], ["cwd"], ["command"]] {
            try await connect(creators: Self.creators(options))
            XCTAssertFalse(rig.model.startsTasks, "\(options)")
            rig.model.front.showNewTask()
            XCTAssertNil(rig.model.front.newTask)
            rig.stop()
        }
        try await connect(creators: Self.creators(["cwd", "command"]))
        let task = try await sheet()
        task.start()
        await task.run?.value
        XCTAssertNotNil(command())
        XCTAssertNil(options(rig.fake.calls("session.new_window").first)?["interactive"], "only options it lists")
    }

    /// The computer comes back with an older Rex while the sheet is up.
    func testAnOpenSheetNoticesThatRexChanged() async throws {
        try await connect()
        let task = try await sheet()
        let world = try XCTUnwrap(world), store = rig.store
        rig.fake.reply("block_creator.list", Self.creators(["cwd"]))
        rig.hooks.set { r in
            guard r.method == "session.bootstrap" else { return world.answer(r) }
            return .result(["client_id": "client:test",
                            "server_status": ["instance_id": "instance-2", "host_id": "host-a"] as JSONObject,
                            "attach_all": ["sessions": store.sessions.map { ["session_id": $0, "label": $0] }] as JSONObject])
        }
        rig.fake.dropAll()
        let back = await eventually { self.rig.server.connectionSerial == 2 && self.rig.server.capabilities.isCurrent }
        XCTAssertTrue(back)
        XCTAssertFalse(task.canStart)
        XCTAssertEqual(task.note, "Rex on Desk is too old for this. Update Rex there.")
        task.start()
        XCTAssertNil(task.run)
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(task.message, "Fix the tests")
    }

    /// A creator list kept over a reconnect counts only once the server has said it is the same one.
    func testAListKeptOverAReconnectIsNotCurrent() {
        let c = ServerCapabilities()
        func connect(_ serial: Int) { c.connected(serial: serial, revision: 18, serverRevision: 18, features: []) }
        connect(1)
        c.status(instance: "i-1", hostID: "host-a")
        XCTAssertFalse(c.isCurrent)
        c.creatorsLoaded(Self.creators(), serial: 1)
        XCTAssertTrue(c.isCurrent)
        connect(2)
        XCTAssertNotNil(c.catalog)
        XCTAssertFalse(c.isCurrent)
        c.status(instance: "i-1", hostID: "host-a")
        XCTAssertTrue(c.isCurrent)
        connect(3)
        c.status(instance: "i-2", hostID: "host-a")
        XCTAssertFalse(c.isCurrent)
    }

    /// The command is made for the computer as it is at the send, not as it was at the tap.
    func testThePlatformIsReadAgainAtTheSend() async throws {
        try await connect()
        let task = try await sheet()
        rig.fake.delay("\(Self.terminal).list_dir", seconds: 0.4)
        task.start()
        rig.server.platform = "windows_amd64"
        await task.run?.value
        XCTAssertEqual(command(), ["claude"])
        XCTAssertEqual(draft(), "Fix the tests")
    }

    func testOnWindowsTheMessageWaitsInCompose() async throws {
        try await connect(platform: "windows_amd64")
        rig.server.prefs.taskAgents[PathRecents.key(server: rig.server.id, host: nil)] = ["claude"]
        let task = try await sheet("Run %PATH% & \"x\"")
        task.choose(.home)
        XCTAssertEqual(task.note, "Claude Code opens first. Your message waits in Compose.")
        task.start()
        await task.run?.value
        XCTAssertEqual(command(), ["claude"])
        status("working")
        let heard = await eventually { self.rig.server.currentMeta("p")?.topStatus?.state == "working" }
        XCTAssertTrue(heard)
        XCTAssertEqual(draft(), "Run %PATH% & \"x\"")
    }

    // MARK: The folder

    /// Nothing starts unless a listing said that the folder is there.
    func testAFolderThatIsntConfirmedStartsNothing() async throws {
        try await connect()
        let task = try await sheet()
        for (status, words) in [("missing", "gone"), ("not_dir", "isn't a folder"), ("denied", "can't open"), ("strange", "Couldn't check")] {
            world.set(status: status)
            task.start()
            await task.run?.value
            XCTAssertTrue(task.problem?.contains(words) == true, "\(status): \(task.problem ?? "nothing said")")
        }
        world.set(status: "ok", refusing: ["a", "b", "x", "y"])
        task.start()
        await task.run?.value
        XCTAssertTrue(task.problem?.contains("Couldn't check") == true, task.problem ?? "nothing said")
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(task.message, "Fix the tests")

        // One pane closed: the next one is asked.
        world.set(refusing: ["a"])
        task.start()
        await task.run?.value
        XCTAssertEqual(starts, 1)
    }

    func testAComputerThatListsNoFoldersStartsOnlyInTheHomeFolder() async throws {
        try await connect(creators: Self.creators(lists: false))
        rig.server.prefs.taskAgents[PathRecents.key(server: rig.server.id, host: nil)] = ["claude"]
        let task = try await sheet()
        task.start()
        await task.run?.value
        XCTAssertTrue(task.problem?.contains("choose Home Folder") == true, task.problem ?? "nothing said")
        XCTAssertEqual(starts, 0)
        task.choose(.home)
        task.start()
        await task.run?.value
        XCTAssertEqual(starts, 1)
        XCTAssertNil(options(rig.fake.calls("session.new_window").first)?["cwd"])
    }

    /// The chosen folder stays when the pane's own arrives later or panes change.
    func testTheChosenFolderDoesNotMove() async throws {
        try await connect()
        rig.fake.delay("\(Self.terminal).process", seconds: 0.4)
        rig.model.front.showNewTask()
        let task = try XCTUnwrap(rig.model.front.newTask)
        XCTAssertNil(task.folder)
        XCTAssertFalse(task.canStart, "not before the folder is known")
        task.choose(.home)
        let listed = await eventually { task.folders == ["/work/app"] }
        XCTAssertTrue(listed)
        XCTAssertEqual(task.folder, .home)
    }

    /// Start right away, with the panes' folders still being read: the tab goes where the folder is.
    func testAFastStartWaitsForTheSessionThatHasTheFolder() async throws {
        for (folder, choice) in [("/work/other", NewTaskModel.Folder.path("/work/other")), ("/Users/sam", .home)] {
            try await connect()
            world.set(folders: ["y": folder])
            rig.server.prefs.taskAgents[PathRecents.key(server: rig.server.id, host: nil)] = ["claude"]
            rig.fake.delay("\(Self.terminal).process", seconds: 0.4)
            rig.model.front.showNewTask()
            let task = try XCTUnwrap(rig.model.front.newTask)
            task.message = "Fix the tests"
            task.choose(choice)
            XCTAssertTrue(task.canStart)
            task.start()
            await task.run?.value
            XCTAssertEqual(rig.fake.calls("session.new_window").first?.str("session_id"), "session:2", folder)
            XCTAssertEqual(rig.fake.count("session.create"), 0)
            rig.stop()
        }
    }

    // MARK: Reads

    /// A shell in a folder `pi` has that title and runs no Pi.
    func testATitleAloneIsNoAgentToRemember() async throws {
        try await connect()
        func event(_ name: String, _ payload: JSONObject) {
            rig.server.handleBlockEvent(sessionID: "session:1", ["block_id": "a", "name": name, "payload": payload])
            rig.server.flush()
        }
        event("title_changed", ["title": "pi"])
        XCTAssertEqual(rig.server.currentAgentKeys().first { $0.blockID == "a" }?.kind, .pi)
        rig.server.rememberAgents()
        XCTAssertEqual(rig.server.knownAgents, [])
        XCTAssertNil(rig.server.localAgent(session: "session:1", block: "a"))
        event("process_changed", ["foreground": ["name": "pi"] as JSONObject])
        let remembered = await eventually { self.rig.server.knownAgents == [.pi] }
        XCTAssertTrue(remembered, "the program itself is remembered as it starts")
    }

    /// Every kind of agent fits in the list, and a start only changes their order.
    func testAStartForgetsNoAgent() async throws {
        try await connect()
        let all = AgentKind.allCases
        rig.server.prefs.taskAgents[PathRecents.key(server: rig.server.id, host: nil)] = all.map(\.rawValue)
        let last = try XCTUnwrap(all.last)
        for i in 0..<10 { rig.server.rememberTask(folder: "/work/\(i)", agent: last) }
        XCTAssertEqual(rig.server.knownAgents, [last] + all.dropLast())
        XCTAssertEqual(rig.server.taskFolders.count, 8)
    }

    /// No pane runs an agent and none is remembered: only a listing can name one.
    func testTheLookFindsProgramsByName() async throws {
        try await connect()
        XCTAssertTrue(rig.server.knownAgents.isEmpty)
        world.set(programs: ["~/.local/bin": ["cursor-agent", "qwen"], "/usr/local/bin": ["codex", "pi"]])
        rig.model.front.showNewTask()
        let task = try XCTUnwrap(rig.model.front.newTask)
        XCTAssertTrue(task.agents.isEmpty)
        XCTAssertTrue(task.findingAgents)
        let found = await eventually { task.agents.count == 4 }
        XCTAssertTrue(found)
        XCTAssertEqual(Set(task.agents), [.codex, .cursor, .pi, .qwen], "a folder and a longer name are no programs")
        let all = await eventually { self.rig.fake.count("\(Self.terminal).list_dir") == 4 }
        XCTAssertTrue(all)
        rig.model.front.closeNewTask(discarding: true)
        _ = try await sheet()
        XCTAssertEqual(rig.fake.count("\(Self.terminal).list_dir"), 4, "once per connection")
    }

    /// With an agent known, the lists are a matter of what they cost: cellular does without them, a slow Wi-Fi doesn't.
    func testWithAnAgentKnownOnlyCellularLeavesTheLookOut() async throws {
        try await connect()
        let server = rig.server, control = server.control
        server.prefs.taskAgents[PathRecents.key(server: server.id, host: nil)] = [AgentKind.claude.rawValue]
        control.tripForTesting = 0.2
        control.pathChanged(satisfied: true, expensive: true, interfaceChanged: false)
        XCTAssertNil(server.agentLook())
        control.pathChanged(satisfied: true, expensive: false, interfaceChanged: false)
        await wait("the slow Wi-Fi to be measured") { control.linkIsSlow }
        XCTAssertNotNil(server.agentLook())
    }

    /// One folder never answers: what the others hold shows, and no sheet asks for it again.
    func testAnUnansweredListingHoldsNothingUp() async throws {
        try await connect()
        world.set(silent: ["list_dir /usr/local/bin"])
        _ = try await sheet()
        XCTAssertEqual(rig.model.front.newTask?.agents, [.claude])
        rig.model.front.closeNewTask(discarding: true)
        _ = try await sheet()
        XCTAssertEqual(rig.fake.count("\(Self.terminal).list_dir"), 4)
    }

    /// None answers: the wait ends, with words for what to do.
    func testTheWaitForAgentsEnds() async throws {
        try await connect()
        world.set(silent: Set(AgentLook.folders.map { "list_dir \($0)" }))
        let task = NewTaskModel(appWindow: rig.model.front, server: rig.server, origin: nil, readWait: .milliseconds(200))
        XCTAssertTrue(task.findingAgents)
        XCTAssertNil(task.note)
        let ended = await eventually { !task.findingAgents }
        XCTAssertTrue(ended)
        XCTAssertEqual(task.note, "Couldn't check which agents Desk has. Start one in a tab once and it shows up here.")
    }

    /// Each pane is asked once, that of the tab on screen first.
    func testEachPaneIsAskedOnce() async throws {
        try await connect()
        _ = try await sheet()
        let all = await eventually { self.rig.fake.count("\(Self.terminal).process") == 4 }
        XCTAssertTrue(all)
        let asked = rig.fake.calls("\(Self.terminal).process").compactMap { $0.str("block_id") }
        XCTAssertEqual(asked.first, "a")
        XCTAssertEqual(asked.sorted(), ["a", "b", "x", "y"])
    }

    /// Four reads are out at most, however long they take and however many sheets ask, and none
    /// starts for a sheet that went.
    func testReadsNeverPileUp() async throws {
        try await connect()
        var view = rig.store.view("session:2")
        view["revision"] = 4
        view["windows"] = view.arr("windows") + (10..<20).map { Store.window("window:\($0)", focused: "n\($0)", single: "n\($0)") }
        rig.store.setView("session:2", view)
        rig.server.refreshView("session:2")
        let more = await eventually { self.rig.server.views["session:2"]?.windows.count == 11 }
        XCTAssertTrue(more)
        rig.fake.forget()
        let reads = { self.rig.fake.count("\(Self.terminal).process") + self.rig.fake.count("\(Self.terminal).list_dir") }

        world.set(silent: ["\(Self.terminal).process", "\(Self.terminal).list_dir"])
        for _ in 0..<3 {
            rig.model.front.showNewTask()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(reads(), 4)
            rig.model.front.closeNewTask(discarding: true)
        }

        // Answers that come make room, and nobody is left to ask for.
        world.set(silent: [])
        rig.fake.delay("\(Self.terminal).process", seconds: 0.3)
        rig.fake.dropAll()
        let back = await eventually { self.rig.server.connectionSerial == 2 && self.rig.server.agentStatesKnown }
        XCTAssertTrue(back)
        rig.fake.forget()
        rig.model.front.showNewTask()
        let four = await eventually { reads() == 4 }
        XCTAssertTrue(four)
        rig.model.front.closeNewTask(discarding: true)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(reads(), 4)
    }
}
