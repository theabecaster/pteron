import GlanceModel
import RexKit
import XCTest
@testable import Pteron

/// What a sync on a slow link keeps behind the first screens of the panes on screen, everything that
/// ends the wait, and that every read is made once.
@MainActor
final class SlowSyncTests: XCTestCase {
    private typealias Rig = ServerEventsTests.Rig
    private static let terminal = ServerEventsTests.terminal
    private static let reads = ["block_creator.list", "hosts.list", "server.version", "server.whoami", "client.keymap",
                                "\(terminal).program_status", "\(terminal).title", "\(terminal).process", "\(terminal).ports"]

    /// The steps of a sync's wait, ended by the test.
    @MainActor
    private final class Steps {
        private(set) var taken = 0
        private var sleepers: [CheckedContinuation<Void, Never>] = []
        var waits: Bool { !sleepers.isEmpty }

        func sleep() async { await withCheckedContinuation { sleepers.append($0) } }

        func pass(_ steps: Int = 1) async {
            for _ in 0..<steps {
                let waiting = await eventually { self.waits }
                XCTAssertTrue(waiting, "after \(taken) steps")
                taken += 1
                end()
            }
        }

        func end() {
            let all = sleepers
            sleepers = []
            for s in all { s.resume() }
        }
    }

    /// A rig with `block:1a` on screen, whose stream waits for a ticket that never comes.
    @MainActor
    private struct Launch {
        let rig: Rig
        let steps = Steps()
        let pane: TerminalStream

        init() async throws {
            rig = try await Rig(revision: 18)
            pane = TerminalStream(control: rig.server.control, sessionID: "session:1", blockID: "block:1a")
            rig.fake.reply("data.connect", .none)
            rig.fake.reply("\(SlowSyncTests.terminal).ports", ["ports": [JSONObject]()])
            rig.server.shownSession = { "session:1" }
            rig.server.holdSleep = { [steps] _ in await steps.sleep() }
        }

        func showPane() {
            rig.server.watchPorts(session: "session:1", block: "block:1a")
            pane.start()
        }

        func connectOnCellular() {
            rig.server.start()
            // In the turn that starts it, so the first welcome finds it.
            rig.server.control.pathChanged(satisfied: true, expensive: true, interfaceChanged: false)
        }

        /// Connected over cellular, with the sync waiting for the pane.
        func held() async {
            showPane()
            connectOnCellular()
            let waits = await eventually { steps.waits }
            XCTAssertTrue(waits)
        }

        func stop() {
            pane.stop()
            rig.stop()
            steps.end()
        }
    }

    /// The calls for what the pane on screen doesn't need, in order.
    private func others(_ rig: Rig) -> [String] { rig.fake.requests.map(\.method).filter(Self.reads.contains) }

    /// Every read of a whole sync was made, each once.
    private func assertWhole(_ rig: Rig, _ why: String, file: StaticString = #filePath, line: UInt = #line) async {
        let whole = await eventually { rig.server.agentsCurrent && !rig.server.syncing && rig.fake.count("\(Self.terminal).ports") >= 4 }
        XCTAssertTrue(whole, why, file: file, line: line)
        for method in Self.reads {
            XCTAssertEqual(rig.fake.count(method), method.hasPrefix(Self.terminal) ? 4 : 1, "\(why): \(method)", file: file, line: line)
        }
    }

    // MARK: The order

    func testOnASlowLinkOnlyTheAttachesGoBeforeThePanesFirstScreen() async throws {
        let l = try await Launch(), rig = l.rig
        defer { l.stop() }
        await l.held()
        XCTAssertTrue(rig.server.synced, "the tabs show")
        XCTAssertEqual(rig.fake.count("session.attach"), 2)
        await l.steps.pass(20)
        XCTAssertEqual(others(rig), [])

        l.pane.stop()
        await l.steps.pass()
        await assertWhole(rig, "no pane owes a screen")
        let panes = rig.fake.requests.filter { $0.method.hasPrefix(Self.terminal) && !$0.method.hasSuffix(".ports") }
        XCTAssertEqual(panes.prefix(3).map { $0.payload.str("block_id") }, ["block:1a", "block:1a", "block:1a"], "its own three first")
        XCTAssertEqual(Set(panes.dropFirst(3).prefix(3).map(\.method)), ["\(Self.terminal).program_status"], "then every agent's state")
        let order = others(rig)
        let last = try XCTUnwrap(order.lastIndex { $0 == "\(Self.terminal).title" || $0 == "\(Self.terminal).process" })
        for m in ["block_creator.list", "\(Self.terminal).ports", "hosts.list", "server.version", "server.whoami", "client.keymap"] {
            XCTAssertGreaterThan(try XCTUnwrap(order.firstIndex(of: m)), last, m)
        }
    }

    /// A pane that waited for the connection sends right behind the sync's first call, on every connection.
    func testNothingLeavesBeforeTheFirstCallOfASync() async throws {
        let l = try await Launch(), rig = l.rig
        defer { l.stop() }
        l.showPane()
        rig.server.start()
        for connection in 1...2 {
            let asked = await eventually { rig.server.connectionSerial == connection && rig.fake.count("data.connect") == 1 }
            XCTAssertTrue(asked)
            XCTAssertEqual(rig.fake.requests.prefix(2).map(\.method), ["session.bootstrap", "data.connect"], "connection \(connection)")
            rig.fake.dropAll()
            rig.fake.forget()
        }
    }

    func testHostsVersionAndWhoamiLeaveTogetherOnASlowLink() async throws {
        let l = try await Launch()
        defer { l.stop() }
        await l.held()
        let together = ["hosts.list", "server.version", "server.whoami"]
        for m in together { l.rig.fake.reply(m, .none) }
        l.rig.server.readNow()
        await l.steps.pass()
        let all = await eventually { together.allSatisfy { l.rig.fake.count($0) == 1 } }
        XCTAssertTrue(all, "none waits for another's answer")
    }

    func testAFastLinkHoldsNothingAndKeepsItsOrder() async throws {
        let l = try await Launch(), rig = l.rig
        defer { l.stop() }
        l.showPane()
        await rig.connect()
        XCTAssertFalse(rig.server.control.linkIsSlow)
        XCTAssertFalse(l.steps.waits)
        let order = others(rig)
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: "block_creator.list")), try XCTUnwrap(order.firstIndex(of: "\(Self.terminal).title")))
        XCTAssertEqual(order.filter { ["hosts.list", "server.version", "server.whoami", "client.keymap"].contains($0) },
                       ["hosts.list", "server.version", "server.whoami", "client.keymap"], "one after the other")
    }

    // MARK: How the wait ends

    func testAfterThreeSecondsTheReadsGo() async throws {
        let l = try await Launch()
        defer { l.stop() }
        await l.held()
        await l.steps.pass(60)
        await assertWhole(l.rig, "three seconds")
        XCTAssertEqual(ServerConnection.holdStep * l.steps.taken, .seconds(3))
    }

    func testWithNoPaneUpItWaitsHalfASecondOnceForEachConnection() async throws {
        let l = try await Launch()
        defer { l.stop() }
        l.connectOnCellular()
        await l.steps.pass(10)
        await assertWhole(l.rig, "no pane came up")
        XCTAssertEqual(ServerConnection.holdStep * l.steps.taken, .milliseconds(500))
        l.rig.server.scheduleResync(after: 0)
        await l.rig.settle(keymapLoads: 2)
        XCTAssertEqual(l.steps.taken, 10)
    }

    func testThePersonEndsItAlsoBeforeItBegan() async throws {
        let l = try await Launch()
        defer { l.stop() }
        await l.held()
        l.rig.server.readNow()
        await l.steps.pass()
        await assertWhole(l.rig, "asked for during the wait")

        let early = try await Launch()
        defer { early.stop() }
        early.showPane()
        early.rig.server.readNow()
        early.connectOnCellular()
        await assertWhole(early.rig, "asked for while it connected")
        XCTAssertEqual(early.steps.taken, 0)
    }

    /// Slow by its answers and not cellular: held the same until an answer is fast, and nothing goes through the gate.
    func testASlowWiFiHoldsUntilAnAnswerIsFast() async throws {
        let l = try await Launch(), rig = l.rig
        defer { l.stop() }
        for m in ["hello", "session.bootstrap", "session.attach"] { rig.fake.delay(m, seconds: 0.25) }
        l.showPane()
        rig.server.start()
        await l.steps.pass()
        XCTAssertEqual(others(rig), [])
        _ = try? await rig.server.control.call("session.list")
        XCTAssertFalse(rig.server.control.linkIsSlow)
        await l.steps.pass()
        await assertWhole(rig, "the link is fast")
        XCTAssertEqual(rig.server.syncCalls.total, 0)
    }

    func testTheBackgroundEndsItAndNothingIsSent() async throws {
        let l = try await Launch()
        defer { l.stop() }
        await l.held()
        l.rig.server.enteredBackground()
        await l.steps.pass()
        let ended = await eventually { !l.rig.server.syncing }
        XCTAssertTrue(ended)
        XCTAssertEqual(others(l.rig), [])
        XCTAssertFalse(l.rig.server.agentsCurrent, "the return reads")
    }

    func testALostConnectionEndsItAndTheNextOneReadsEverythingOnce() async throws {
        let l = try await Launch()
        defer { l.stop() }
        await l.held()
        l.rig.fake.dropAll()
        let lost = await eventually { l.rig.server.control.state != .connected }
        XCTAssertTrue(lost)
        await l.steps.pass()
        let again = await eventually { l.rig.server.connectionSerial == 2 && l.steps.waits }
        XCTAssertTrue(again, "the pane owes its screen on the new connection too")
        XCTAssertEqual(others(l.rig), [])
        l.rig.server.readNow()
        await l.steps.pass()
        await assertWhole(l.rig, "the next connection")
    }

    func testAnotherSyncTakesThePlaceOfOneThatWaits() async throws {
        let l = try await Launch()
        defer { l.stop() }
        await l.held()
        l.rig.server.scheduleResync(after: 0)
        await l.steps.pass()
        let second = await eventually { l.rig.fake.count("session.bootstrap") == 2 && l.steps.waits }
        XCTAssertTrue(second)
        XCTAssertEqual(others(l.rig), [])
        await l.rig.server.refresh()
        await l.steps.pass()
        await assertWhole(l.rig, "a pull to refresh")
    }

    /// A pane that closed during the wait isn't asked about.
    func testAfterTheWaitOnlyPanesThatAreStillThereAreRead() async throws {
        let l = try await Launch()
        defer { l.stop() }
        await l.held()
        l.rig.fake.send(event: "session_destroyed", ["session_id": "session:2"])
        let gone = await eventually { l.rig.server.sessions.count == 1 }
        XCTAssertTrue(gone)
        l.rig.server.readNow()
        await l.steps.pass()
        await l.rig.settle()
        XCTAssertEqual(Set(l.rig.fake.calls("\(Self.terminal).title").compactMap { $0.str("block_id") }), ["block:1a", "block:1b"])
    }

    // MARK: What the app does for the person

    /// The lists of every computer end the wait in the same turn. A pane that is opened is itself what the sync waits for.
    func testOnlyWhatShowsTheReadsEndsTheWait() throws {
        typealias Way = (why: String, ends: Bool, go: @MainActor (AppModel, ServerConnection) -> Void)
        let ways: [Way] = [
            ("the palette", true, { m, _ in m.front.palette.open(.anything, target: nil) }),
            ("the agents and the sidebar", true, { m, _ in m.readEverythingNow() }),
            ("the link to whoever waits", true, { m, _ in m.openLink(DeepLink.waiting.url) }),
            ("another tab", false, { m, s in m.front.select(s, session: "s", window: "w") }),
            ("a tapped notification or widget row", false, { m, s in
                m.openLink(PaneLink(server: s.id.uuidString, session: "s", window: "w", block: "b").url)
            }),
            ("an action on a notification", false, { m, s in
                _ = m.actionChannel(to: .init(server: s.id.uuidString, session: "s", block: "b", record: "r", fp: "f"), fromNotification: true)
            }),
        ]
        for way in ways {
            let name = "SlowSyncTests-\(UUID().uuidString)"
            let d = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { d.removePersistentDomain(forName: name) }
            let prefs = Prefs(defaults: d)
            prefs.servers = [ServerConfig(name: "Desk", url: "https://desk.example.ts.net")]
            let m = AppModel(prefs: prefs, connect: false)
            m.startServer = { _ in }
            m.rebuildServers()
            let s = try XCTUnwrap(m.servers.first)
            XCTAssertEqual(s.holdLeft, ServerConnection.longestHold)
            way.go(m, s)
            XCTAssertEqual(s.holdLeft, way.ends ? .zero : ServerConnection.longestHold, way.why)
        }
    }

    // MARK: The keymap

    func testAKeymapThatIsUnchangedIsNotReadAgain() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        rig.setConfigHash("h")
        await rig.connect()
        await rig.server.bootstrap()
        XCTAssertEqual(rig.fake.count("client.keymap"), 1, "the same process, file, client and revision")
        rig.setConfigHash("h2")
        await rig.server.bootstrap()
        XCTAssertEqual(rig.fake.count("client.keymap"), 2, "another file")
        // What that read brought names "h".
        rig.setConfigHash("h")
        await rig.server.bootstrap()
        XCTAssertEqual(rig.fake.count("client.keymap"), 2)
        rig.setInstance("instance-2")
        await rig.server.bootstrap()
        XCTAssertEqual(rig.fake.count("client.keymap"), 3, "another process")
    }

    func testAKeymapIsReadAgainForANewClientAfterAFailureAndWithoutAFile() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        rig.setConfigHash("h")
        rig.fake.reply("client.keymap", .error(code: "internal", status: 500))
        await rig.connect()
        await rig.server.bootstrap()
        XCTAssertEqual(rig.fake.count("client.keymap"), 2, "the first read failed")
        rig.fake.reply("client.keymap", ["bindings": [JSONObject](), "config": ["hash": "h", "instance_id": "instance-1"] as JSONObject])
        await rig.server.bootstrap()
        await rig.server.bootstrap()
        XCTAssertEqual(rig.fake.count("client.keymap"), 3)
        // The server keeps the app's actions by client.
        rig.fake.dropAll()
        await rig.settle(keymapLoads: 4)
        XCTAssertEqual(rig.fake.count("client.keymap"), 4)
        for none in [nil, ""] as [String?] {
            let before = rig.fake.count("client.keymap")
            rig.setConfigHash(none)
            await rig.server.bootstrap()
            XCTAssertEqual(rig.fake.count("client.keymap"), before + 1, "no file to go by")
        }
    }
    /// A server that names no client keeps nothing to go by.
    func testAKeymapReadWithoutAClientIsReadAgain() async throws {
        let rig = try await Rig(revision: 18)
        defer { rig.stop() }
        rig.fake.namesClient = false
        rig.setConfigHash("h")
        await rig.connect()
        await rig.server.bootstrap()
        XCTAssertEqual(rig.fake.count("client.keymap"), 2)
    }
}
