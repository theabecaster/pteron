import RexKit
import XCTest
@testable import Pteron

/// Removing a computer in Settings: its connection ends for good once the clean-ups that need it
/// are done, and the tab on screen goes with it.
@MainActor
final class RemoveComputerTests: XCTestCase {
    @MainActor private final class Flag { var on = false }
    private var fake: FakeRexServer!
    private var address = ""
    private var model: AppModel!

    override func setUp() async throws {
        fake = try FakeRexServer(revision: 24, serverRevision: 24)
        address = try await fake.start()
        for (method, reply) in [("program_status", ["records": [JSONObject]()]), ("title", ["title": "zsh"]),
                                ("process", ["foreground": ["name": "zsh"] as JSONObject])] as [(String, JSONObject)] {
            fake.reply("\(ServerEventsTests.terminal).\(method)", reply)
        }
        fake.reply("hosts.list", ["hosts": [JSONObject]()])
        fake.reply("server.version", ["platform": "darwin_arm64"])
        fake.reply("server.whoami", [:])
        fake.reply("client.keymap", ["bindings": [JSONObject](), "config": ["hash": "h", "instance_id": "instance-1"] as JSONObject])
        fake.reply("block_creator.list", ServerEventsTests.creators())
        fake.reply("block.close", [:])
        let name = "RemoveComputerTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        model = AppModel(prefs: Prefs(defaults: d), connect: false)
        model.sceneVisible()
        answer(blocks: [])
    }

    override func tearDown() async throws {
        for s in model.servers {
            model.treeBlocks.ledger.forget(server: s.id)
            s.stop()
        }
        model = nil
        fake.stop()
        fake = nil
    }

    /// `blocks`: this phone's fs blocks in the answer to `session.list_blocks`, which the
    /// clean-ups ask first. Nil: it never answers.
    private func answer(blocks: [String]?) {
        let label = model.treeBlocks.label
        fake.onRequest { r in
            switch r.method {
            case "session.bootstrap": return .result(ServerEventsTests.bootstrap(["session:1", "session:2"]))
            case "session.attach", "session.view":
                return .result(["view": ServerEventsTests.view(r.payload.str("session_id") ?? "")])
            case "session.list_blocks":
                guard let blocks else { return FakeRexServer.Reply.none }
                return .result(["blocks": blocks.map { ["block_id": $0, "flavor": FsBlock.flavor, "label": label] as JSONObject }])
            default: return nil
            }
        }
    }

    private func eventually(_ seconds: Double = 60, _ condition: () -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(5)) }
        return condition()
    }

    /// Adds computers at the fake's address and waits for their first syncs.
    private func add(_ names: String...) async -> [ServerConnection] {
        let configs = names.map { ServerConfig(name: $0, url: address) }
        model.prefs.servers += configs
        model.rebuildServers()
        let added = configs.compactMap { model.server($0.id) }
        let synced = await eventually { added.allSatisfy { $0.synced && !$0.syncing } }
        XCTAssertTrue(synced)
        return added
    }

    private func remove(_ s: ServerConnection) {
        model.prefs.servers.removeAll { $0.id == s.id }
        model.rebuildServers()
    }

    func testARemovedComputersConnectionEndsAtOnceWithNothingToCleanUp() async {
        let s = await add("Desk")[0]
        XCTAssertEqual(s.control.state, .connected)
        remove(s)
        XCTAssertEqual(s.control.state, .idle)
        XCTAssertEqual(s.phase, .idle)
    }

    func testAComputerRemovedInTheTurnItWasAddedNeverConnects() async throws {
        let config = ServerConfig(name: "Desk", url: address)
        model.prefs.servers.append(config)
        model.rebuildServers()
        let s = try XCTUnwrap(model.server(config.id))
        remove(s)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(s.control.state, .idle)
        XCTAssertEqual(fake.count("session.bootstrap"), 0)
    }

    func testAComputerThatIsDownIsNotTriedAgainOnceRemoved() async {
        let s = await add("Desk")[0]
        fake.stop()
        let down = await eventually { s.control.state != .connected }
        XCTAssertTrue(down)
        model.treeBlocks.ledger.remember(server: s.id, session: "session:1", block: "block:fs")
        remove(s)
        XCTAssertEqual(s.control.state, .idle, "nothing can be cleaned up there: at once")
    }

    func testTheConnectionEndsOnlyAfterTheBlocksThisPhoneMadeAreClosed() async {
        let s = await add("Desk")[0]
        answer(blocks: ["block:fs"])
        model.treeBlocks.ledger.remember(server: s.id, session: "session:1", block: "block:fs")
        remove(s)
        XCTAssertEqual(s.control.state, .connected, "the clean-up needs it")
        let ended = await eventually { s.control.state == .idle }
        XCTAssertTrue(ended)
        XCTAssertEqual(fake.calls("block.close").compactMap { $0.str("block_id") }, ["block:fs"])
        XCTAssertTrue(model.treeBlocks.ledger.sessions(server: s.id).isEmpty)
    }

    /// A folder listing or a file still under way has its block closed too, before the end.
    func testABlockInUseIsClosedBeforeTheConnectionEnds() async {
        let s = await add("Desk")[0]
        fake.reply("session.new_block", ["block_id": "block:used"])
        answer(blocks: ["block:used"])
        let (over, end) = AsyncStream<Void>.makeStream()
        let used = Flag()
        let trees = model.treeBlocks
        let work = Task {
            try? await trees.with(s, session: "session:1") { _ in
                used.on = true
                for await _ in over {}
            }
        }
        let using = await eventually { used.on }
        XCTAssertTrue(using)
        remove(s)
        let ended = await eventually { s.control.state == .idle }
        XCTAssertTrue(ended)
        XCTAssertEqual(fake.calls("block.close").compactMap { $0.str("block_id") }, ["block:used"])
        end.finish()
        await work.value
    }

    /// A clean-up that gets no answer does not keep the connection. The same computer added
    /// again meanwhile has its own, which the old one's end does not touch.
    func testACleanUpWithNoAnswerIsBoundedAndTheComputerAddedAgainStays() async {
        let s = await add("Desk")[0]
        answer(blocks: nil)
        model.treeBlocks.ledger.remember(server: s.id, session: "session:1", block: "block:fs")
        remove(s)
        let again = await add("Desk")[0]
        XCTAssertFalse(again === s)
        let ended = await eventually { s.control.state == .idle }
        XCTAssertTrue(ended)
        XCTAssertEqual(again.control.state, .connected)
        XCTAssertTrue(again.synced)
        XCTAssertEqual(model.servers.map(\.id), [again.id])
        model.treeBlocks.ledger.forget(server: s.id)
    }

    func testTheTabOnScreenGoesWithItsComputerAndAnotherIsPicked() async {
        let both = await add("Desk", "Laptop")
        let shown = Selection(serverID: both[0].id, sessionID: "session:2", windowID: "window:2")
        model.front.selection = shown
        remove(both[0])
        XCTAssertEqual(model.front.selection, Selection(serverID: both[1].id, sessionID: "session:1", windowID: "window:1"),
                       "in the same turn, as a launch would pick")
        remove(both[1])
        XCTAssertNil(model.front.selection, "no computer is left")
    }

    func testRemovingAnotherComputerLeavesTheTabOnScreen() async {
        let both = await add("Desk", "Laptop")
        let shown = Selection(serverID: both[0].id, sessionID: "session:2", windowID: "window:2")
        model.front.selection = shown
        remove(both[1])
        XCTAssertEqual(model.front.selection, shown)
    }
}
