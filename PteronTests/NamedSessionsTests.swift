import RexKit
import XCTest
@testable import Pteron

/// The sessions a sync names in `session.bootstrap`, and what was heard while a sync was out.
@MainActor
final class NamedSessionsTests: XCTestCase {
    private typealias Rig = ServerEventsTests.Rig

    private func named(_ rig: Rig) -> [[String]] {
        rig.fake.calls("session.bootstrap").map { $0["attach_session_ids"] as? [String] ?? ["not sent"] }
    }

    private func attached(_ rig: Rig) -> [String] { rig.fake.calls("session.attach").compactMap { $0.str("session_id") } }

    private func reconnect(_ rig: Rig) async {
        rig.fake.forget()
        rig.fake.dropAll()
        let back = await eventually { rig.server.connectionSerial == 2 && rig.fake.count("client.keymap") == 1 && !rig.server.syncing }
        XCTAssertTrue(back)
    }

    // MARK: What is named

    func testAFirstSyncNamesWhatTheLastLaunchSawAndAttachesNothingMore() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        rig.attachNamed()
        rig.server.shownSession = { "session:2" }
        rig.server.hiddenSessions = { ["session:9"] }
        rig.server.savedSessions = { ["session:1", "block:1a", "session:9", "session:2", "session:gone"] }
        await rig.connect()
        XCTAssertEqual(named(rig), [["session:2", "session:1", "session:gone"]])
        XCTAssertEqual(attached(rig), [])
        XCTAssertEqual(rig.server.sessions.map(\.id), ["session:1", "session:2"], "the server's order, and none it doesn't have")
        XCTAssertEqual(Set(rig.server.views.keys), ["session:1", "session:2"])
        XCTAssertFalse(rig.server.readFailed)
    }

    func testAReconnectNamesTheLiveSessionsAndAttachesTheNewOne() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        rig.attachNamed()
        await rig.connect()
        XCTAssertEqual(named(rig), [[]], "nothing is known at a first launch")
        XCTAssertEqual(Set(attached(rig)), ["session:1", "session:2"])
        rig.setSessions(["session:1", "session:2", "session:3"])
        await reconnect(rig)
        XCTAssertEqual(named(rig), [["session:1", "session:2"]])
        XCTAssertEqual(attached(rig), ["session:3"])
        XCTAssertEqual(rig.server.sessions.map(\.id), ["session:1", "session:2", "session:3"])
        XCTAssertEqual(rig.server.views.count, 3)
    }

    func testAServerThatKnowsNoNamesHasEverySessionAttached() async throws {
        let rig = try await Rig(revision: 13)
        defer { rig.stop() }
        await rig.connect()
        await reconnect(rig)
        XCTAssertEqual(named(rig), [["session:1", "session:2"]])
        XCTAssertEqual(Set(attached(rig)), ["session:1", "session:2"])
        XCTAssertEqual(rig.server.views.count, 2)
    }

    func testNoMoreAreNamedThanTheBound() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        rig.server.shownSession = { "session:99" }
        rig.server.savedSessions = { (1...99).map { "session:\($0)" } }
        await rig.connect()
        XCTAssertEqual(named(rig).first?.count, ServerConnection.namedSessions)
        XCTAssertEqual(named(rig).first?.first, "session:99")
    }

    // MARK: A refusal

    func testARefusedSyncIsMadeOnceMoreWithNothingNamed() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        rig.server.savedSessions = { ["session:1"] }
        rig.fake.onRequest { r in
            switch r.method {
            case "session.bootstrap":
                let named = r.payload["attach_session_ids"] as? [String] ?? []
                return named.isEmpty ? .result(ServerEventsTests.bootstrap(["session:1"])) : .error(code: "too_large", status: 413)
            case "session.attach": return .result(["view": ServerEventsTests.view("session:1")])
            default: return nil
            }
        }
        await rig.connect()
        XCTAssertEqual(named(rig), [["session:1"], []])
        XCTAssertEqual(rig.server.connectionSerial, 2, "part of the refused call may have taken effect")
        await rig.server.bootstrap()
        XCTAssertEqual(named(rig), [["session:1"], [], []])
    }

    func testASyncThatIsAlwaysRefusedDoesNotLoop() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        rig.server.savedSessions = { ["session:1"] }
        rig.fake.onRequest { $0.method == "session.bootstrap" ? .error(code: "internal", status: 500) : nil }
        rig.server.start()
        let twice = await eventually { rig.fake.count("session.bootstrap") == 2 && !rig.server.syncing }
        XCTAssertTrue(twice)
        // Longer than the wait before the first retry.
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(named(rig), [["session:1"], []])
        XCTAssertEqual(rig.server.connectionSerial, 2)
        XCTAssertNotNil(rig.server.lastError)
    }

    // MARK: What is heard while a sync is out

    /// A second sync whose attaches are late, once its bootstrap has been answered.
    private func syncing(_ rig: Rig) async -> Task<Void, Never> {
        await rig.connect()
        rig.fake.forget()
        rig.fake.delay("session.attach", seconds: 1)
        let server = rig.server
        let sync = Task { await server.bootstrap() }
        let out = await eventually { rig.fake.count("session.attach") == 2 }
        XCTAssertTrue(out)
        return sync
    }

    func testASessionThatGoesDuringASyncStaysGone() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let sync = await syncing(rig)
        rig.fake.send(event: "session_destroyed", ["session_id": "session:2"])
        await sync.value
        XCTAssertEqual(rig.server.sessions.map(\.id), ["session:1"])
        XCTAssertEqual(Set(rig.server.views.keys), ["session:1"])
    }

    func testASessionMadeDuringASyncStays() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let sync = await syncing(rig)
        rig.fake.send(event: "session_created", ["session": ["session_id": "session:3", "label": "new"] as JSONObject])
        await sync.value
        XCTAssertEqual(rig.server.sessions.map(\.id), ["session:1", "session:2", "session:3"])
    }

    func testANewerViewHeardDuringASyncIsNotRolledBack() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let sync = await syncing(rig)
        rig.server.apply(view: SessionView(ServerEventsTests.view("session:1", extra: ["block:1c"])))
        await sync.value
        XCTAssertEqual(rig.server.views["session:1"]?.revision, 4)
    }

    // MARK: Putting the two together

    private func view(_ id: String, _ revision: Int) -> SessionView { SessionView(["session_id": id, "revision": revision]) }

    func testTheNewerOfTwoViewsCounts() {
        var news = SyncNews()
        news.read(view("a", 5))
        news.read(view("a", 4))
        news.read(view("b", 1))
        let views = news.views(["a": view("a", 3), "b": view("b", 2), "c": view("c", 9)])
        XCTAssertEqual(views.mapValues(\.revision), ["a": 5, "b": 2, "c": 9])
    }

    func testAnAnswerForASessionThatWentIsNotTaken() {
        var news = SyncNews()
        news.went("a")
        news.read(view("a", 5))
        XCTAssertEqual(news.views(["a": view("a", 4)]), [:])
        XCTAssertEqual(news.sessions([SessionEntry(id: "a", label: "")], now: [SessionEntry(id: "a", label: "")]), [])
    }

    func testASessionUndoCloseBringsBackStays() {
        var news = SyncNews()
        news.went("a")
        news.came("a")
        XCTAssertEqual(news.sessions([], now: [SessionEntry(id: "a", label: ""), SessionEntry(id: "old", label: "")]).map(\.id), ["a"])
    }
}
