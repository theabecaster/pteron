import Foundation
import RexKit
import XCTest
@testable import Pteron

/// New Task against a Rex server in this process: one request per start, nothing typed, the
/// message in one safe place whatever happens, and the folder the person saw.
@MainActor
final class NewTaskModelTests: XCTestCase {
    private typealias Rig = PanesServerTests.Rig
    private static let terminal = PanesServerTests.terminal
    private var rig: Rig!
    private var pool: TerminalHostPool!

    /// The creator list of a server that starts tasks.
    nonisolated static func creators(_ options: [String] = ["cwd", "command", "interactive"]) -> JSONObject {
        let known = Dictionary(uniqueKeysWithValues: options.map { ($0, [:] as JSONObject) })
        return ["creators": [["name": terminalName, "host_id": "host-a", "api": ["methods": ["list_dir": [:] as JSONObject] as JSONObject] as JSONObject,
                              "flavors": [["flavor": "\(terminalName).shell", "options_schema": ["properties": known] as JSONObject] as JSONObject],
        ] as JSONObject]]
    }
    private nonisolated static let terminalName = "com.superlogical.terminal"

    private func connect(platform: String = "darwin_arm64", creators: JSONObject = NewTaskModelTests.creators()) async throws {
        rig = try await Rig()
        rig.fake.reply("block_creator.list", creators)
        rig.fake.reply("server.version", ["platform": platform])
        rig.fake.reply("session.new_window", ["window_id": "window:9", "block_ids": ["p"]])
        rig.fake.reply("\(Self.terminal).process", ["foreground": ["name": "claude", "cwd": "/work/app"] as JSONObject])
        rig.fake.reply("\(Self.terminal).list_dir", ["path": "/work/app", "home": "/Users/sam", "status": "ok", "entries": [
            ["name": "claude", "file": true] as JSONObject, ["name": "codex", "file": false] as JSONObject,
            ["name": "opencode-old", "file": true] as JSONObject,
        ]])
        await rig.connect()
        _ = await eventually { self.rig.server.platform != nil }
        rig.model.servers = [rig.server]
        pool = TerminalHostPool()
        rig.model.palette.pool = pool
        rig.model.selection = Selection(serverID: rig.server.id, sessionID: "session:1", windowID: "window:1")
        // The new tab, as the session's next view has it.
        var view = rig.store.view("session:1")
        view["revision"] = 4
        view["windows"] = view.arr("windows") + [PanesServerTests.Store.window("window:9", focused: "p", single: "p")]
        rig.store.setView("session:1", view)
        rig.fake.forget()
    }

    override func tearDown() async throws {
        rig?.stop()
        rig = nil
        pool = nil
    }

    private func sheet(_ message: String = "Fix the tests") async throws -> NewTaskModel {
        rig.model.showNewTask()
        let task = try XCTUnwrap(rig.model.newTask)
        task.message = message
        let ready = await eventually { task.canStart && !task.findingAgents }
        XCTAssertTrue(ready)
        return task
    }

    private func draft(_ session: String = "session:1", _ block: String = "p") -> String {
        pool.composeSlots.slot(for: .init(server: rig.server.id, session: session, block: block)).text
    }

    private func options(_ call: JSONObject?) -> JSONObject? { call?.obj("layout")?.obj("block")?.obj("options") }

    private func status(_ state: String) {
        rig.fake.send(session: "session:1", event: "block_event", [
            "block_id": "p", "name": "program_status_changed",
            "payload": ["id": "claude", "record": ["app": "claude", "state": state] as JSONObject] as JSONObject,
        ])
    }

    func testStartMakesOneTabWithTheMessageAndTypesNothing() async throws {
        try await connect()
        let task = try await sheet()
        XCTAssertEqual(task.folder, .path("/work/app"))
        XCTAssertEqual(task.agent, .claude)
        XCTAssertNil(task.note)
        task.start()
        task.start()
        await task.run?.value

        XCTAssertNil(rig.model.newTask, "the sheet closed")
        XCTAssertEqual(rig.fake.count("session.new_window"), 1, "two taps, one tab")
        let sent = options(rig.fake.calls("session.new_window").first)
        XCTAssertEqual(sent?["command"] as? [String], ["claude", "Fix the tests"])
        XCTAssertEqual(sent?.str("cwd"), "/work/app")
        XCTAssertEqual(sent?.bool("interactive"), true)
        XCTAssertEqual(rig.fake.count("\(Self.terminal).write"), 0)
        XCTAssertEqual(draft(), "Fix the tests", "until the agent has it")
        let shown = await eventually { self.rig.model.openRequest?.selection.windowID == "window:9" }
        XCTAssertTrue(shown)

        status("working")
        let cleared = await eventually { self.draft().isEmpty }
        XCTAssertTrue(cleared)
        XCTAssertEqual(rig.server.taskFolders, ["/work/app"])
    }

    /// The four plain listings find programs by their exact file name.
    func testTheLookFindsProgramsByName() async throws {
        try await connect()
        let task = try await sheet()
        XCTAssertEqual(task.agents, [.claude], "a folder and a longer name are no programs")
        XCTAssertEqual(rig.fake.count("\(Self.terminal).list_dir"), 4)
        rig.model.closeNewTask(discarding: true)
        _ = try await sheet()
        XCTAssertEqual(rig.fake.count("\(Self.terminal).list_dir"), 4, "once per connection")
    }

    func testAnUnknownFateIsNeverSentAgainByItself() async throws {
        try await connect()
        let task = try await sheet()
        rig.fake.reply("session.new_window", .none)
        task.start()
        let left = await eventually { self.rig.fake.count("session.new_window") == 1 }
        XCTAssertTrue(left)
        rig.fake.dropAll()
        await task.run?.value
        XCTAssertEqual(task.problem, "The connection dropped. Check the tabs before trying again.")
        XCTAssertEqual(task.message, "Fix the tests")
        XCTAssertTrue(rig.model.newTask === task, "the sheet stays")
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(rig.fake.count("session.new_window"), 1)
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
        rig.model.closeNewTask(discarding: true)
        await task.run?.value
        XCTAssertEqual(draft(), "Fix the tests")
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(rig.model.openRequest, "nothing moves the person after Cancel")
    }

    /// The sheet went while the request was out, and the request failed: the next sheet has it.
    func testAFailureAfterTheSheetWentBringsTheMessageBack() async throws {
        try await connect()
        let task = try await sheet()
        rig.fake.reply("session.new_window", .error(code: "conflict", status: 409))
        rig.fake.delay("session.new_window", seconds: 0.3)
        task.start()
        let left = await eventually { self.rig.fake.count("session.new_window") == 1 }
        XCTAssertTrue(left)
        rig.model.closeNewTask()
        await task.run?.value
        rig.model.showNewTask()
        XCTAssertEqual(rig.model.newTask?.message, "Fix the tests")
    }

    func testAFolderThatIsGoneStartsNothing() async throws {
        try await connect()
        let task = try await sheet()
        for (status, words) in [("missing", "gone"), ("not_dir", "isn't a folder"), ("denied", "can't open")] {
            rig.fake.reply("\(Self.terminal).list_dir", ["path": "/work/app", "status": status])
            task.start()
            await task.run?.value
            XCTAssertTrue(task.problem?.contains(words) == true, task.problem ?? "nothing said")
        }
        XCTAssertEqual(rig.fake.count("session.new_window"), 0)
        XCTAssertEqual(task.message, "Fix the tests")
    }

    /// The chosen folder stays when the pane's own arrives later or panes change.
    func testTheChosenFolderDoesNotMove() async throws {
        try await connect()
        rig.fake.delay("\(Self.terminal).process", seconds: 0.4)
        rig.model.showNewTask()
        let task = try XCTUnwrap(rig.model.newTask)
        XCTAssertNil(task.folder)
        XCTAssertFalse(task.canStart, "not before the folder is known")
        task.choose(.home)
        try? await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(task.folder, .home)
        XCTAssertEqual(task.folders, ["/work/app"])
    }

    func testOnWindowsTheMessageWaitsInCompose() async throws {
        try await connect(platform: "windows_amd64")
        rig.server.prefs.taskAgents[PathRecents.key(server: rig.server.id, host: nil)] = ["claude"]
        let task = try await sheet("Run %PATH% & \"x\"")
        task.choose(.home)
        XCTAssertEqual(task.note, "Claude Code opens first. Your message waits in Compose.")
        task.start()
        await task.run?.value
        XCTAssertEqual(options(rig.fake.calls("session.new_window").first)?["command"] as? [String], ["claude"])
        status("working")
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(draft(), "Run %PATH% & \"x\"")
    }

    func testAnOlderRexIsNotOfferedIt() async throws {
        for options in [[], ["cwd"], ["command"]] {
            try await connect(creators: Self.creators(options))
            XCTAssertFalse(rig.model.startsTasks, "\(options)")
            rig.model.showNewTask()
            XCTAssertNil(rig.model.newTask)
            rig.stop()
        }
        try await connect(creators: Self.creators(["cwd", "command"]))
        let task = try await sheet()
        task.start()
        await task.run?.value
        XCTAssertNil(options(rig.fake.calls("session.new_window").first)?["interactive"], "only options it lists")
    }

    /// The agent ended before the app heard that its tab was made.
    func testALaunchThatFailsAtOnceBringsTheMessageBack() async throws {
        try await connect()
        let task = try await sheet()
        rig.fake.delay("session.new_window", seconds: 0.3)
        task.start()
        let left = await eventually { self.rig.fake.count("session.new_window") == 1 }
        XCTAssertTrue(left)
        rig.fake.send(session: "session:1", event: "block_event",
                      ["block_id": "p", "name": "child_exited", "payload": ["exit_code": 127] as JSONObject])
        await task.run?.value
        XCTAssertTrue(draft().isEmpty)
        rig.model.showNewTask()
        XCTAssertEqual(rig.model.newTask?.message, "Fix the tests")
    }

    /// `session.create` names the tab under `initial_windows`.
    func testATaskWithNoSessionMakesOne() async throws {
        try await connect()
        rig.fake.reply("session.create", ["session_id": "session:7", "initial_windows": [
            ["window_id": "window:7", "block_ids": ["q"]] as JSONObject,
        ]])
        let made = try await rig.server.startTask(session: nil, folder: nil, command: ["claude"])
        XCTAssertEqual(made, .init(session: "session:7", window: "window:7", block: "q"))
        let window = rig.fake.calls("session.create").first?.arr("initial_windows").first
        XCTAssertEqual(options(window)?["command"] as? [String], ["claude"])
        XCTAssertNil(options(window)?["cwd"])
    }

    /// A push tapped with the sheet up closes it: what was written is there next time. Cancel drops it.
    func testOnlyCancelDropsTheMessage() async throws {
        try await connect()
        _ = try await sheet("Half a thought")
        rig.model.closeNewTask()
        rig.model.showNewTask()
        XCTAssertEqual(rig.model.newTask?.message, "Half a thought")
        rig.model.closeNewTask(discarding: true)
        rig.model.showNewTask()
        XCTAssertEqual(rig.model.newTask?.message, "")
    }

    private func eventually(seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }
}
