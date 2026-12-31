import GlanceModel
import RexKit
import XCTest
@testable import Pteron
@testable import RexKit

/// What a sync on a slow link keeps behind the first screen of the pane on screen (`FrontHold`),
/// everything that lets it go, and that nothing of it is lost.
@MainActor
final class FrontHoldTests: XCTestCase {
    private typealias Rig = ServerEventsTests.Rig
    private static let terminal = ServerEventsTests.terminal

    /// The hold's own waits, ended by the test.
    @MainActor
    private final class Naps {
        private(set) var asked: [Duration] = []
        private var sleepers: [CheckedContinuation<Void, Never>] = []
        func sleep(_ d: Duration) async {
            asked.append(d)
            await withCheckedContinuation { sleepers.append($0) }
        }
        func end() {
            let all = sleepers
            sleepers = []
            for s in all { s.resume() }
        }
    }

    // MARK: The hold by itself

    private func waiting(_ hold: FrontHold, mounts: Bool = false) async -> Task<Void, Never> {
        let t = Task { @MainActor in await hold.wait(mounts: mounts) }
        _ = await eventually { hold.isHolding }
        return t
    }

    func testNothingIsHeldWithoutAPaneThatWaitsForItsScreen() async {
        let hold = FrontHold()
        await hold.wait(mounts: false)
        hold.note("a", .awaited)
        hold.note("a", .arrived)
        await hold.wait(mounts: false)
        XCTAssertFalse(hold.isHolding)
    }

    func testTheScreensOfASplitEndItWithTheLast() async {
        let naps = Naps(), hold = FrontHold(sleep: { await naps.sleep($0) })
        hold.note("a", .awaited)
        hold.note("b", .awaited)
        let t = await waiting(hold)
        hold.note("a", .arrived)
        XCTAssertTrue(hold.isHolding)
        hold.note("b", .arrived)
        XCTAssertFalse(hold.isHolding)
        await t.value
        naps.end()
    }

    func testOnePaneThatGetsNoScreenEndsIt() async {
        let naps = Naps(), hold = FrontHold(sleep: { await naps.sleep($0) })
        hold.note("a", .awaited)
        hold.note("b", .awaited)
        let t = await waiting(hold)
        hold.note("other", .lost)
        XCTAssertTrue(hold.isHolding, "a pane it doesn't wait for")
        hold.note("a", .lost)
        XCTAssertFalse(hold.isHolding)
        await t.value
        naps.end()
    }

    func testItEndsAfterThreeSeconds() async {
        let naps = Naps(), hold = FrontHold(sleep: { await naps.sleep($0) })
        hold.note("a", .awaited)
        let t = await waiting(hold)
        _ = await eventually { naps.asked.count == 1 }
        XCTAssertEqual(naps.asked, [.seconds(3)])
        naps.end()
        await t.value
        XCTAssertFalse(hold.isHolding)
    }

    func testATabWhosePaneDoesNotComeUpHoldsForHalfASecond() async {
        let naps = Naps(), hold = FrontHold(sleep: { await naps.sleep($0) })
        let t = await waiting(hold, mounts: true)
        _ = await eventually { naps.asked.count == 1 }
        XCTAssertEqual(naps.asked, [.milliseconds(500)])
        naps.end()
        await t.value
        XCTAssertFalse(hold.isHolding)
    }

    func testAPaneThatComesUpInTimeGetsTheRestOfTheThreeSeconds() async {
        let naps = Naps(), hold = FrontHold(sleep: { await naps.sleep($0) })
        let t = await waiting(hold, mounts: true)
        _ = await eventually { naps.asked.count == 1 }
        hold.note("a", .awaited)
        naps.end()
        _ = await eventually { naps.asked.count == 2 }
        XCTAssertEqual(naps.asked, [.milliseconds(500), .milliseconds(2500)])
        XCTAssertTrue(hold.isHolding)
        naps.end()
        await t.value
        XCTAssertFalse(hold.isHolding)
    }

    // MARK: A sync

    /// The calls a sync makes for what the pane on screen doesn't need.
    private func others(_ rig: Rig) -> [String] {
        rig.fake.requests.map(\.method).filter { $0 != "session.bootstrap" && $0 != "session.attach" }
    }

    /// Connects over cellular with `block:1a` on screen, waiting for its first screen, and returns once the sync holds.
    private func held(_ naps: Naps) async throws -> Rig {
        let rig = try await Rig(revision: 18, frontHold: FrontHold(sleep: { await naps.sleep($0) }))
        rig.fake.reply("\(Self.terminal).ports", ["ports": [JSONObject]()])
        rig.server.shownSession = { "session:1" }
        rig.server.watchPorts(session: "session:1", block: "block:1a")
        rig.server.frontHold.note("block:1a", .awaited)
        connectOnCellular(rig)
        let holds = await eventually { rig.server.frontHold.isHolding }
        XCTAssertTrue(holds)
        return rig
    }

    private func connectOnCellular(_ rig: Rig) {
        rig.server.start()
        // In the turn that starts it, so the first welcome finds it.
        rig.server.control.pathChanged(satisfied: true, expensive: true, interfaceChanged: false)
    }

    /// Every read of a first sync was made, each once.
    private func assertWhole(_ rig: Rig, _ why: String, file: StaticString = #filePath, line: UInt = #line) async {
        await rig.settle()
        _ = await eventually { rig.fake.count("\(Self.terminal).ports") == 4 }
        for (method, times) in ["block_creator.list": 1, "hosts.list": 1, "server.version": 1, "server.whoami": 1, "client.keymap": 1,
                                "\(Self.terminal).program_status": 4, "\(Self.terminal).title": 4, "\(Self.terminal).process": 4,
                                "\(Self.terminal).ports": 4] {
            XCTAssertEqual(rig.fake.count(method), times, "\(why): \(method)", file: file, line: line)
        }
        XCTAssertTrue(rig.server.agentsCurrent, why, file: file, line: line)
    }

    func testOnASlowLinkOnlyTheAttachesGoBeforeThePanesFirstScreen() async throws {
        let naps = Naps(), rig = try await held(naps)
        defer { rig.stop(); naps.end() }
        XCTAssertTrue(rig.server.synced, "the tabs show")
        XCTAssertEqual(rig.fake.count("session.attach"), 2)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(others(rig), [])

        rig.server.frontHold.note("block:1a", .arrived)
        await assertWhole(rig, "the screen came")
        let reads = rig.fake.requests.filter { $0.method.hasPrefix(Self.terminal) && !$0.method.hasSuffix(".ports") }
        XCTAssertEqual(reads.prefix(3).map { $0.payload.str("block_id") }, ["block:1a", "block:1a", "block:1a"], "its own three first")
        XCTAssertEqual(Set(reads.dropFirst(3).prefix(3).map(\.method)), ["\(Self.terminal).program_status"], "then every agent's state")
        let order = others(rig)
        let last = try XCTUnwrap(order.lastIndex { $0 == "\(Self.terminal).title" || $0 == "\(Self.terminal).process" })
        for m in ["block_creator.list", "\(Self.terminal).ports", "hosts.list", "server.version", "server.whoami", "client.keymap"] {
            XCTAssertGreaterThan(try XCTUnwrap(order.firstIndex(of: m)), last, m)
        }
    }

    func testHostsVersionAndWhoamiLeaveTogetherOnASlowLink() async throws {
        let naps = Naps(), rig = try await held(naps)
        defer { rig.stop(); naps.end() }
        for m in ["hosts.list", "server.version", "server.whoami"] { rig.fake.reply(m, .none) }
        rig.server.frontHold.note("block:1a", .arrived)
        let all = await eventually { ["hosts.list", "server.version", "server.whoami"].allSatisfy { rig.fake.count($0) == 1 } }
        XCTAssertTrue(all, "none waits for another's answer")
    }

    /// Whatever ends the wait, every read is made after it, once.
    func testEveryEndOfTheWaitLetsAllTheReadsGo() async throws {
        let ends: [(String, @MainActor (Rig, Naps) -> Void)] = [
            ("the pane failed, closed or left the screen", { rig, _ in rig.server.frontHold.note("block:1a", .lost) }),
            ("three seconds", { _, naps in naps.end() }),
            ("the person asked for something else", { rig, _ in rig.server.readNow() }),
        ]
        for (why, end) in ends {
            let naps = Naps(), rig = try await held(naps)
            if why == "three seconds" { _ = await eventually { naps.asked == [.seconds(3)] } }
            end(rig, naps)
            await assertWhole(rig, why)
            rig.stop()
            naps.end()
        }
    }

    func testTheBackgroundAndAPullToRefreshEndTheWait() async throws {
        let ends: [(String, @MainActor (ServerConnection) -> Void)] = [
            ("background", { $0.enteredBackground() }),
            ("pull", { s in Task { await s.refresh() } }),
        ]
        for (why, end) in ends {
            let naps = Naps(), rig = try await held(naps)
            end(rig.server)
            let ended = await eventually { !rig.server.frontHold.isHolding && rig.fake.count("server.whoami") >= 1 }
            XCTAssertTrue(ended, why)
            rig.stop()
            naps.end()
        }
    }

    /// The connection is lost under the wait: nothing of that sync goes out on the next connection by
    /// itself, whose own sync makes every read.
    func testALostConnectionEndsTheWaitAndTheNextOneReadsEverything() async throws {
        let naps = Naps(), rig = try await held(naps)
        defer { rig.stop(); naps.end() }
        rig.fake.dropAll()
        let ended = await eventually { !rig.server.frontHold.isHolding }
        XCTAssertTrue(ended)
        XCTAssertEqual(others(rig), [])
        let again = await eventually { rig.server.connectionSerial == 2 && rig.server.frontHold.isHolding }
        XCTAssertTrue(again, "the pane still waits, on the new connection too")
        rig.server.frontHold.note("block:1a", .arrived)
        await assertWhole(rig, "the next connection")
    }

    func testAskedForSomethingBeforeTheWaitASyncDoesNotWait() async throws {
        let naps = Naps()
        let rig = try await Rig(revision: 18, frontHold: FrontHold(sleep: { await naps.sleep($0) }))
        defer { rig.stop(); naps.end() }
        rig.fake.reply("\(Self.terminal).ports", ["ports": [JSONObject]()])
        rig.server.watchPorts(session: "session:1", block: "block:1a")
        rig.server.frontHold.note("block:1a", .awaited)
        rig.server.readNow()
        connectOnCellular(rig)
        await assertWhole(rig, "the palette opened while it connected")
        XCTAssertEqual(naps.asked, [])
    }

    func testASyncWithNoPaneToWaitForDoesNotWaitAndOneConnectionWaitsOnce() async throws {
        let naps = Naps()
        let rig = try await Rig(revision: 18, frontHold: FrontHold(sleep: { await naps.sleep($0) }))
        defer { rig.stop(); naps.end() }
        connectOnCellular(rig)
        await rig.settle()
        XCTAssertEqual(naps.asked, [], "no tab of this computer is on screen")
        // A later sync of the same connection, with a pane that waits.
        rig.server.watchPorts(session: "session:1", block: "block:1a")
        rig.server.frontHold.note("block:1a", .awaited)
        await rig.server.bootstrap()
        XCTAssertEqual(naps.asked, [])
    }

    /// A launch has picked no tab when its first sync lands: the pane comes up in the next turns.
    func testALaunchHoldsForTheTabItIsAboutToShow() async throws {
        let naps = Naps()
        let rig = try await Rig(revision: 18, frontHold: FrontHold(sleep: { await naps.sleep($0) }))
        defer { rig.stop(); naps.end() }
        rig.server.shownSession = { "session:2" }
        connectOnCellular(rig)
        _ = await eventually { naps.asked == [.milliseconds(500)] }
        XCTAssertEqual(naps.asked, [.milliseconds(500)])
        XCTAssertEqual(others(rig), [])
        naps.end()
        await rig.settle()
        XCTAssertEqual(rig.fake.count("server.whoami"), 1)
    }

    func testAFastLinkHoldsNothingAndReadsTheCreatorsFirstAsBefore() async throws {
        let naps = Naps()
        let rig = try await Rig(revision: 18, frontHold: FrontHold(sleep: { await naps.sleep($0) }))
        defer { rig.stop(); naps.end() }
        rig.server.watchPorts(session: "session:1", block: "block:1a")
        rig.server.frontHold.note("block:1a", .awaited)
        await rig.connect()
        XCTAssertEqual(naps.asked, [])
        XCTAssertFalse(rig.server.control.linkIsSlow)
        let order = rig.fake.requests.map(\.method)
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: "block_creator.list")),
                          try XCTUnwrap(order.firstIndex(of: "\(Self.terminal).title")))
        XCTAssertEqual(order.filter { ["hosts.list", "server.version", "server.whoami", "client.keymap"].contains($0) },
                       ["hosts.list", "server.version", "server.whoami", "client.keymap"], "one after the other")
    }

    /// Slow by its answers and not cellular: held the same, and nothing goes through the gate.
    func testASlowWiFiHoldsTooAndKeepsItsWidth() async throws {
        let naps = Naps()
        let rig = try await Rig(revision: 18, frontHold: FrontHold(sleep: { await naps.sleep($0) }))
        defer { rig.stop(); naps.end() }
        for m in ["hello", "session.bootstrap"] { rig.fake.delay(m, seconds: 0.25) }
        rig.server.watchPorts(session: "session:1", block: "block:1a")
        rig.server.frontHold.note("block:1a", .awaited)
        rig.server.start()
        let holds = await eventually { rig.server.frontHold.isHolding }
        XCTAssertTrue(holds)
        XCTAssertEqual(others(rig), [])
        rig.server.frontHold.note("block:1a", .arrived)
        await rig.settle()
        XCTAssertEqual(rig.fake.count("block_creator.list"), 1)
        XCTAssertEqual(rig.server.syncCalls.total, 0)
    }

    // MARK: What the app does for the person

    /// A way to something besides the pane on screen lets a sync's reads go, in the same turn.
    func testWhateverThePersonGoesForEndsTheWait() async throws {
        let ways: [(String, @MainActor (AppModel, ServerConnection) -> Void)] = [
            ("another tab", { m, s in m.front.select(s, session: "s", window: "w") }),
            ("a pane of it", { m, s in _ = m.front.openPane(s, session: "s", window: nil, block: nil) }),
            ("the palette", { m, _ in m.front.palette.open(.anything, target: nil) }),
            ("the sidebar", { m, _ in m.readEverythingNow() }),
            ("the link to whoever waits", { m, _ in m.openLink(DeepLink.waiting.url) }),
            ("a tapped notification or widget row", { m, s in
                m.openLink(PaneLink(server: s.id.uuidString, session: "s", window: "w", block: "b").url)
            }),
            ("the watch", { m, s in _ = m.actionChannel(to: .init(server: s.id.uuidString, session: "s", block: "b", record: "r", fp: "f")) }),
            ("an action on a notification", { m, s in
                _ = m.actionChannel(to: .init(server: s.id.uuidString, session: "s", block: "b", record: "r", fp: "f"), fromNotification: true)
            }),
        ]
        for (why, go) in ways {
            let name = "FrontHoldTests-\(UUID().uuidString)"
            let d = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { d.removePersistentDomain(forName: name) }
            let prefs = Prefs(defaults: d)
            prefs.servers = [ServerConfig(name: "Desk", url: "https://desk.example.ts.net")]
            let m = AppModel(prefs: prefs, connect: false)
            m.startServer = { _ in }
            let s = try XCTUnwrap(m.servers.first)
            let t = await waiting(s.frontHold, mounts: true)
            go(m, s)
            XCTAssertFalse(s.frontHold.isHolding, why)
            s.frontHold.release()
            await t.value
        }
    }

    // MARK: What a pane's host says

    func testAHostSaysWhenItsPaneWaitsForAScreenAndWhenItHasOne() async throws {
        let panes = PaneBaseline()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 600))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.isHidden = false
        do {
            let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
            let stream = TerminalStream(control: control, sessionID: "s", blockID: "b")
            let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
            var said: [FrontHold.Arrival] = []
            host.onArrival = { said.append($0) }
            func says(_ body: () -> Void) -> [FrontHold.Arrival] {
                said = []
                body()
                return said
            }
            XCTAssertEqual(says { host.streamStatus(.connecting) }, [], "a pane off screen holds nothing")
            host.frame = CGRect(x: 0, y: 0, width: 360, height: 500)
            window.addSubview(host)
            host.layoutIfNeeded()
            // A fresh start: live is not a screen yet.
            XCTAssertEqual(says { host.streamStatus(.connecting) }, [.awaited])
            XCTAssertEqual(says { host.streamStatus(.live) }, [])
            XCTAssertEqual(says { _ = host.streamGhosttySnapshot(.begin); _ = host.streamGhosttySnapshot(.ready) }, [.arrived])
            // A RESUME shows what the pane has.
            XCTAssertEqual(says { host.streamStatus(.reconnecting) }, [.awaited])
            XCTAssertEqual(says { host.streamStatus(.live) }, [.arrived])
            // The screen as text, a failure, an end, and the way off the screen.
            XCTAssertEqual(says { host.streamSnapshot("x") }, [.arrived])
            XCTAssertEqual(says { host.streamStatus(.failed("no")) }, [.lost])
            XCTAssertEqual(says { host.streamStatus(.ended("closed")) }, [.lost])
            XCTAssertEqual(says { host.removeFromSuperview() }, [.lost])
            host.stop()
        }
        window.isHidden = true
        let gone = await panes.cleared()
        XCTAssertTrue(gone, "LEAKCHECK: \(panes.left) panes left")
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
}
