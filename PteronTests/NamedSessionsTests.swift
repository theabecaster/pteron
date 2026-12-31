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
        XCTAssertNil(rig.fake.lastHello?["reconnect_token"], "and the client it took effect for isn't gone on with")
        await rig.server.bootstrap()
        XCTAssertEqual(named(rig), [["session:1"], [], []])
        rig.fake.onRequest { $0.method == "session.bootstrap" ? .error(code: "internal", status: 500) : nil }
        await rig.server.bootstrap()
        XCTAssertEqual(rig.server.control.state, .connected, "a later sync's refusal leaves what shows")
        XCTAssertNotNil(rig.server.lastError)
    }

    func testAConnectionThatIsRefusedEverySyncStopsUntilTryAgain() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        rig.server.savedSessions = { ["session:1"] }
        rig.fake.onRequest { $0.method == "session.bootstrap" ? .error(code: "internal", status: 500) : nil }
        rig.server.start()
        let stopped = await eventually { rig.server.control.retryStopped && rig.server.phase != .online }
        XCTAssertTrue(stopped)
        XCTAssertEqual(named(rig), [["session:1"], []])
        XCTAssertFalse(rig.server.synced)
        rig.fake.onRequest { r in
            switch r.method {
            case "session.bootstrap": return .result(ServerEventsTests.bootstrap(["session:1"]))
            case "session.attach": return .result(["view": ServerEventsTests.view("session:1")])
            default: return nil
            }
        }
        rig.server.retryNow()
        await rig.settle()
        XCTAssertEqual(named(rig), [["session:1"], [], []])
        XCTAssertEqual(rig.server.sessions.map(\.id), ["session:1"])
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

    func testASessionThePersonMakesDuringASyncStays() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        let sync = await syncing(rig)
        rig.fake.reply("session.create", ["session_id": "session:3"])
        let made = await rig.server.createSession(label: "new")
        await sync.value
        XCTAssertEqual(made, "session:3")
        XCTAssertEqual(rig.server.sessions.map(\.id), ["session:1", "session:2", "session:3"])
    }

    // MARK: What is heard while one session or the list is read

    func testAViewOfASessionThatWentIsNotTaken() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        let server = rig.server
        rig.fake.forget()
        for m in ["session.view", "session.attach"] { rig.fake.delay(m, seconds: 1) }
        let reads = [Task { await server.reloadView("session:2") }, Task { await server.attach("session:2") }]
        let out = await eventually { rig.fake.count("session.view") + rig.fake.count("session.attach") == 2 }
        XCTAssertTrue(out)
        rig.fake.send(event: "session_destroyed", ["session_id": "session:2"])
        for r in reads { await r.value }
        XCTAssertEqual(server.sessions.map(\.id), ["session:1"])
        XCTAssertNil(server.views["session:2"])
    }

    func testAListReadIsOlderThanWhatCameAndWentMeanwhile() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        await rig.connect()
        rig.fake.forget()
        rig.fake.delay("session.list", seconds: 1)
        rig.server.reloadSessionList()
        let out = await eventually { rig.fake.count("session.list") == 1 }
        XCTAssertTrue(out)
        rig.fake.send(event: "session_destroyed", ["session_id": "session:2"])
        rig.fake.send(event: "session_created", ["session": ["session_id": "session:3", "label": "new"] as JSONObject])
        let read = await eventually { rig.server.sessionListTask == nil && rig.server.views["session:3"] != nil }
        XCTAssertTrue(read)
        XCTAssertEqual(rig.server.sessions.map(\.id), ["session:1", "session:3"])
        XCTAssertEqual(rig.fake.count("session.list"), 1)
    }

    // MARK: Putting the two together

    private func view(_ id: String, _ revision: Int) -> SessionView { SessionView(["session_id": id, "revision": revision]) }

    private func entries(_ ids: String...) -> [SessionEntry] { ids.map { SessionEntry(id: $0, label: "") } }

    func testTheNewerOfTwoViewsCounts() {
        var news = SessionNews()
        let asked = news.ask()
        news.noteRead(view("a", 5))
        news.noteRead(view("a", 4))
        news.noteRead(view("b", 1))
        let views = news.views(["a": view("a", 3), "b": view("b", 2), "c": view("c", 9)], since: asked)
        XCTAssertEqual(views.mapValues(\.revision), ["a": 5, "b": 2, "c": 9])
    }

    func testAnAnswerForASessionThatWentIsNotTakenAlsoWhenItIsBack() {
        var news = SessionNews()
        let asked = news.ask()
        news.noteRead(view("a", 5))
        news.noteWent("a")
        XCTAssertEqual(news.views(["a": view("a", 4)], since: asked), [:])
        XCTAssertEqual(news.sessions(entries("a"), now: entries("a"), since: asked), [])
        news.noteCame("a")
        XCTAssertTrue(news.hasGone("a", since: asked), "a view asked for before is of what closed")
        XCTAssertEqual(news.sessions([], now: entries("a", "old"), since: asked), entries("a"))
    }

    /// Two questions are out: each answer is held against what came after its own question.
    func testNewsCountsOnlyForWhatWasAskedBeforeIt() {
        var news = SessionNews()
        let first = news.ask()
        news.noteWent("a")
        let second = news.ask()
        XCTAssertTrue(news.hasGone("a", since: first))
        XCTAssertFalse(news.hasGone("a", since: second))
        news.answered()
        XCTAssertTrue(news.hasGone("a", since: first), "one is still out")
        news.answered()
        XCTAssertFalse(news.hasGone("a", since: first), "nothing is kept")
        news.noteWent("b")
        XCTAssertFalse(news.hasGone("b", since: second))
    }
}
